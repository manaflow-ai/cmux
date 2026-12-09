#!/usr/bin/env bash
# ensure-swift.sh: put the pinned Swift 6.2 toolchain on PATH for a Linux CI job, with no job container.
#
# Linux Swift jobs used to declare `container: swift:6.2-noble` only to get this toolchain, so they asked for
# cmux-has-docker, a label no owned runner carries (25 jobs queued from 2026-12-07 17:20Z with none running).
# Leo, 2026-12-08: "but why bother" / "why docker". Now they run on plain cmux-linux (or its overflow) and call this.
#
# Order: the owned-ci image's baked copy (/opt/swift-6.2, cmuxterm-hq build-fleet/owned-ci/Dockerfile); else the
# runner's tool cache from an earlier job; else the swift.org tarball, checked against SWIFT_SHA256, into the tool
# cache. The runtime libraries the toolchain links (the swift:6.2-noble image's list) are installed with sudo when
# missing. Writes the bin directory to $GITHUB_PATH when set and prints it as the last line.
set -euo pipefail

SWIFT_VERSION=6.2.4  # the swift:6.2-noble image these jobs pinned (sha256:d6f8f611...) reports 6.2.4
SWIFT_SHA256=15608c4fa0364ef906014343d81639cf58169e8a40de2b2d3503c3f35a8bb66d  # swift-6.2.4-RELEASE-ubuntu24.04.tar.gz
SWIFT_URL="https://download.swift.org/swift-${SWIFT_VERSION}-release/ubuntu2404/swift-${SWIFT_VERSION}-RELEASE/swift-${SWIFT_VERSION}-RELEASE-ubuntu24.04.tar.gz"
# swift:6.2-noble's Dockerfile apt list (the toolchain's link and runtime needs).
DEPS=(binutils git gnupg2 libc6-dev libcurl4-openssl-dev libedit2 libgcc-13-dev libncurses-dev libpython3-dev
      libsqlite3-0 libstdc++-13-dev libxml2-dev libz3-dev pkg-config tzdata unzip zlib1g-dev)

have() { [ -x "$1/swift" ] && "$1/swift" --version 2>/dev/null | grep -q "Swift version ${SWIFT_VERSION} "; }

bin=""
for dir in /opt/swift-6.2/usr/bin "${RUNNER_TOOL_CACHE:-$HOME/.cache}/swift-${SWIFT_VERSION}/usr/bin"; do
  if have "$dir"; then bin="$dir"; break; fi
done

missing=()
for p in "${DEPS[@]}"; do dpkg -s "$p" >/dev/null 2>&1 || missing+=("$p"); done
sudo=""; [ "$(id -u)" = 0 ] || sudo="sudo -n"
if [ "${#missing[@]}" -gt 0 ] && [ -n "$sudo" ] && ! sudo -n true 2>/dev/null; then
  # A host runner with no sudo (cmux-runner-pool "runner has no sudo"): try the toolchain without them; a build that
  # needs one fails loudly on its own, and this names them.
  echo "::warning::ensure-swift: no sudo here, so not installing ${missing[*]}" >&2
  missing=()
fi
# The install goes through apt-retry.sh, not a loop of its own. This used to run a bounded `apt-get update` (80 s) three
# times with -qq: when the Ubuntu archive stalled from a Blacksmith runner (2026-12-09 06:28-07:27Z, 5 of 9
# mobile-core-linux runs on feat-cmux-next, e.g. cmux run 48251313906), each update hit its cap, the step spent
# 80+5+80+10+80 = 255 s, printed no apt line, and failed "could not install libcurl4-openssl-dev". apt-retry.sh bounds
# each call too, but moves the Ubuntu sources to the next mirror when the archive does not answer, retries a mid-sync
# mirror, finishes a cut dpkg, and prints apt's own error. First one try on the runner's current lists with no update
# at all (hosted images ship them; usually only the missing package itself is fetched).
if [ "${#missing[@]}" -gt 0 ]; then
  here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  # Through scripts/ci/timeout.sh, not a bare `timeout`: macOS has none (CiScriptsCallPortableTimeout).
  bound=(bash "$here/timeout.sh" --kill-after=10)
  install=(-y -qq --no-install-recommends "${missing[@]}")
  if ! "${bound[@]}" 300 $sudo env DEBIAN_FRONTEND=noninteractive \
       apt-get install -o Acquire::Retries=3 -o Acquire::http::Timeout=30 "${install[@]}" >&2; then
    echo "ensure-swift: ${missing[*]} not installable from the current lists; updating through apt-retry.sh" >&2
    bash "$here/apt-retry.sh" "${install[@]}" >&2 ||
      { echo "::error::ensure-swift: could not install ${missing[*]} (apt-retry.sh exit $?; apt's error is above)" >&2; exit 1; }
  fi
fi

if [ -z "$bin" ]; then
  dest="${RUNNER_TOOL_CACHE:-$HOME/.cache}/swift-${SWIFT_VERSION}"
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' EXIT
  curl -fsSL --retry 3 -o "$tmp/swift.tgz" "$SWIFT_URL"
  echo "${SWIFT_SHA256}  $tmp/swift.tgz" | sha256sum -c - >/dev/null
  mkdir -p "$tmp/x"
  tar -xzf "$tmp/swift.tgz" -C "$tmp/x" --strip-components=1
  mkdir -p "$(dirname "$dest")"
  rm -rf "$dest.new"; mv "$tmp/x" "$dest.new"; rm -rf "$dest"; mv "$dest.new" "$dest"
  bin="$dest/usr/bin"
  have "$bin" || { echo "::error::ensure-swift: $bin/swift is not Swift ${SWIFT_VERSION}" >&2; exit 1; }
fi

[ -n "${GITHUB_PATH:-}" ] && echo "$bin" >> "$GITHUB_PATH"
"$bin/swift" --version >&2
echo "$bin"
