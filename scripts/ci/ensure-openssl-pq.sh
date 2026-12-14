#!/usr/bin/env bash
# An `openssl` that checks and makes ML-DSA-87 signatures (OpenSSL 3.5 or newer), for every job that runs
# scripts/cmux-next/web-ota-pointer.py: the signed update envelopes carry an ML-DSA-87 signature beside the
# Ed25519 one once web-update-keys.json names a partner, and that script refuses to sign or check one with an
# older OpenSSL (Ubuntu 24.04 and Debian 12 ship 3.0).
#
# Uses the first OpenSSL 3.5+ it finds (PATH, then Homebrew's openssl@3); otherwise builds the pinned
# release below from source once per machine (about two minutes) into HOME's cache keyed by its sha256. Prints
# the binary's path and, under GitHub Actions, sets CMUX_OPENSSL for the job's later steps.
#
#   ensure-openssl-pq.sh            find or build, then set CMUX_OPENSSL
#   ensure-openssl-pq.sh --check    exit 0 when OPENSSL (or `openssl`) is 3.5 or newer, 1 otherwise
set -euo pipefail

OPENSSL_VERSION=3.5.10
# From the release's own .sha256 asset and GitHub's asset digest (2026-12-06); checked before extraction.
OPENSSL_SHA256=809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03
OPENSSL_URL="https://github.com/openssl/openssl/releases/download/openssl-${OPENSSL_VERSION}/openssl-${OPENSSL_VERSION}.tar.gz"

has_ml_dsa() { # BINARY
  local version
  version="$("$1" version 2>/dev/null)" || return 1
  [[ "$version" =~ ^OpenSSL\ ([0-9]+)\.([0-9]+) ]] || return 1
  local major="${BASH_REMATCH[1]}" minor="${BASH_REMATCH[2]}"
  ((major > 3 || (major == 3 && minor >= 5)))
}

if [[ "${1:-}" == "--check" ]]; then
  has_ml_dsa "${OPENSSL:-openssl}"
  exit
fi

found=""
candidates=("${CMUX_OPENSSL:-}")
if [[ -n "${PATH:-}" ]]; then
  IFS=: read -r -a path_dirs < <(printf '%s\n' "$PATH")
  for dir in "${path_dirs[@]}"; do
    [[ -n "$dir" ]] && candidates+=("$dir/openssl")
  done
fi
candidates+=(/opt/homebrew/opt/openssl@3/bin/openssl /usr/local/opt/openssl@3/bin/openssl)
for candidate in "${candidates[@]}"; do
  if [[ -n "$candidate" && -x "$candidate" ]] && has_ml_dsa "$candidate"; then
    found="$candidate"
    break
  fi
done

if [[ -z "$found" ]]; then
  # HOME's cache first: an owned elastic runner (<host>-el-<hex>) gives each job a fresh work dir, RUNNER_TOOL_CACHE
  # included, while every unit on a host shares HOME, so a tool-cache copy was rebuilt on every job (2.5 min of each
  # cmux-machine-channel point job, run 49355773067). Detector: scripts/ci/tests/ensure-openssl-pq-cache.test.sh.
  cache="${CMUX_OPENSSL_CACHE:-${HOME:-${RUNNER_TOOL_CACHE:-/tmp}}/.cache/cmux-openssl/${OPENSSL_SHA256:0:16}}"
  mkdir -p "$(dirname "$cache")"
  cache="$(cd "$(dirname "$cache")" && pwd -P)/$(basename "$cache")"
  found="$cache/bin/openssl"
  if ! { [[ -x "$found" ]] && has_ml_dsa "$found"; }; then
    work="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/openssl-build.XXXXXX")"
    stage_dir=""
    trap 'rm -rf "$work" ${stage_dir:+"$stage_dir"}' EXIT
    curl --proto '=https' --tlsv1.2 --fail --silent --show-error --location --connect-timeout 10 \
      --max-time 300 --retry 5 --retry-delay 2 --retry-all-errors --output "$work/src.tar.gz" "$OPENSSL_URL"
    got="$( (sha256sum "$work/src.tar.gz" 2>/dev/null || shasum -a 256 "$work/src.tar.gz") | cut -d' ' -f1)"
    if [[ "$got" != "$OPENSSL_SHA256" ]]; then
      echo "ensure-openssl-pq: $OPENSSL_URL has sha256 $got, not the pinned $OPENSSL_SHA256" >&2
      exit 1
    fi
    tar -xzf "$work/src.tar.gz" -C "$work"
    jobs="$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)"
    (
      cd "$work/openssl-${OPENSSL_VERSION}"
      ./Configure --prefix="$cache" --libdir=lib no-shared no-tests no-docs >"$work/configure.log" 2>&1 ||
        { tail -40 "$work/configure.log" >&2; exit 1; }
      make -j"$jobs" >"$work/make.log" 2>&1 || { tail -40 "$work/make.log" >&2; exit 1; }
      # Staged, then moved into place whole: a build stopped midway never leaves a half-installed cache.
      make install_sw DESTDIR="$work/stage" >"$work/install.log" 2>&1 || { tail -40 "$work/install.log" >&2; exit 1; }
    )
    stage_parent="$(dirname "$cache")"
    stage_dir="$(mktemp -d "$stage_parent/.openssl-stage.XXXXXX")"
    mv "$work/stage$cache" "$stage_dir/install"
    # Atomic rename(2) on the same filesystem: fails cleanly with EEXIST/ENOTEMPTY if a sibling
    # runner job already published $cache (unlike `mv`, which would nest `$cache/install`).
    if python3 -c 'import os, sys; os.rename(sys.argv[1], sys.argv[2])' "$stage_dir/install" "$cache" 2>/dev/null; then
      rmdir "$stage_dir" 2>/dev/null || true
    else
      rm -rf "$stage_dir"
    fi
    stage_dir=""
    has_ml_dsa "$found" || { echo "ensure-openssl-pq: the built $found has no ML-DSA" >&2; exit 1; }
  fi
fi

echo "ensure-openssl-pq: $found ($("$found" version))"
if [[ -n "${GITHUB_ENV:-}" ]]; then
  echo "CMUX_OPENSSL=$found" >>"$GITHUB_ENV"
fi
