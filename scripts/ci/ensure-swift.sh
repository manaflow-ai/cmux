#!/usr/bin/env bash
# ensure-swift.sh: put the pinned Swift 6.2 toolchain on PATH for a Linux CI job, with no job container.
#
# Linux Swift jobs used to declare `container: swift:6.2-noble` only to get this toolchain, so they asked for
# cmux-has-docker, a label no owned runner carries (25 jobs queued from 2026-12-07 17:20Z with none running).
# Leo, 2026-12-08: "but why bother" / "why docker". Now they run on plain cmux-linux (or its overflow) and call this.
#
# Order: already on PATH; else the baked image/host copy (/opt/swift-6.2); else the runner's tool cache from an
# earlier job (${RUNNER_TOOL_CACHE}/swift-6.2.4 or /opt/hostedtoolcache/swift-6.2.4); else the swift.org tarball,
# checked against SWIFT_SHA256, into the tool cache. The runtime libraries the toolchain links (the swift:6.2-noble
# image's list) are installed with sudo when missing. Writes the bin directory to $GITHUB_PATH when set and prints
# it as the last line.
set -euo pipefail

SWIFT_VERSION=6.2.4  # the swift:6.2-noble image these jobs pinned (sha256:d6f8f611...) reports 6.2.4
case "$(uname -m)" in
  x86_64)
    SWIFT_ARCH_SUFFIX=""
    SWIFT_SHA256=15608c4fa0364ef906014343d81639cf58169e8a40de2b2d3503c3f35a8bb66d  # swift-6.2.4-RELEASE-ubuntu24.04.tar.gz
    ;;
  aarch64)
    SWIFT_ARCH_SUFFIX="-aarch64"
    SWIFT_SHA256=420bcde2ee4b2a36e49524b15373d0cb24eb4b679103f8cc8349af8a768832b7  # swift-6.2.4-RELEASE-ubuntu24.04-aarch64.tar.gz
    ;;
  *)
    echo "::error::ensure-swift: unsupported Linux architecture $(uname -m)" >&2
    exit 1
    ;;
esac
SWIFT_URL="https://download.swift.org/swift-${SWIFT_VERSION}-release/ubuntu2404${SWIFT_ARCH_SUFFIX}/swift-${SWIFT_VERSION}-RELEASE/swift-${SWIFT_VERSION}-RELEASE-ubuntu24.04${SWIFT_ARCH_SUFFIX}.tar.gz"
# swift:6.2-noble's Dockerfile apt list (the toolchain's link and runtime needs).
DEPS=(binutils git gnupg2 libc6-dev libcurl4-openssl-dev libedit2 libgcc-13-dev libncurses-dev libpython3-dev
      libsqlite3-0 libstdc++-13-dev libxml2-dev libz3-dev pkg-config tzdata unzip zlib1g-dev)

have() { [ -x "$1/swift" ] && "$1/swift" --version 2>/dev/null | grep -q "Swift version ${SWIFT_VERSION} "; }

bin=""
if p="$(command -v swift 2>/dev/null)" && have "$(dirname "$p")"; then
  bin="$(dirname "$p")"
else
  for dir in \
    /opt/swift-6.2/usr/bin \
    "${RUNNER_TOOL_CACHE:-$HOME/.cache}/swift-${SWIFT_VERSION}/usr/bin" \
    "/opt/hostedtoolcache/swift-${SWIFT_VERSION}/usr/bin"; do
    if have "$dir"; then bin="$dir"; break; fi
  done
fi

missing=()
for p in "${DEPS[@]}"; do dpkg -s "$p" >/dev/null 2>&1 || missing+=("$p"); done
sudo=""; [ "$(id -u)" = 0 ] || sudo="sudo -n"
if [ "${#missing[@]}" -gt 0 ] && [ -n "$sudo" ] && ! sudo -n true 2>/dev/null; then
  # A host runner with no sudo (cmux-runner-pool "runner has no sudo"): try the toolchain without them; a build that
  # needs one fails loudly on its own, and this names them.
  echo "::warning::ensure-swift: no sudo here, so not installing ${missing[*]}" >&2
  missing=()
fi
if [ "${#missing[@]}" -gt 0 ]; then
  # apt-retry.sh bounds the package-list refresh and the install, rotates mirrors on a mid-sync mirror and heals an
  # interrupted dpkg (tests/test_ci_workflow_apt_mirror_sync.py), so this script keeps no retry loop of its own.
  # To stderr: callers read the bin directory off stdout, so apt's reason for a failure would be lost there.
  bash "$(dirname "${BASH_SOURCE[0]}")/apt-retry.sh" -y -qq --no-install-recommends "${missing[@]}" >&2 ||
    { echo "::error::ensure-swift: could not install ${missing[*]}" >&2; exit 1; }
fi

if [ -z "$bin" ]; then
  dest="${RUNNER_TOOL_CACHE:-$HOME/.cache}/swift-${SWIFT_VERSION}"
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' EXIT
  script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  swift_prism="$script_dir/swift_toolchain_prism_cache.py"
  swift_arch="$(uname -m)"
  from_prism=0
  if [ -f "$swift_prism" ] && command -v python3 >/dev/null 2>&1       && python3 -I "$swift_prism" restore --version "$SWIFT_VERSION" --arch "$swift_arch" --sha256 "$SWIFT_SHA256" --dest "$tmp/swift.tgz" >/dev/null 2>&1       && [ -f "$tmp/swift.tgz" ]; then
    from_prism=1
    echo "ensure-swift: swift ${SWIFT_VERSION} tarball from prism-cas" >&2
  else
    curl -fsSL --retry 3 -o "$tmp/swift.tgz" "$SWIFT_URL"
  fi
  echo "${SWIFT_SHA256}  $tmp/swift.tgz" | sha256sum -c - >/dev/null
  if [ "$from_prism" = 0 ] && [ -f "$swift_prism" ] && command -v python3 >/dev/null 2>&1; then
    python3 -I "$swift_prism" store --version "$SWIFT_VERSION" --arch "$swift_arch" --sha256 "$SWIFT_SHA256" --src "$tmp/swift.tgz" >/dev/null 2>&1 || true
  fi
  mkdir -p "$tmp/x"
  if command -v pigz >/dev/null 2>&1; then
    pigz -dc "$tmp/swift.tgz" | tar -xf - -C "$tmp/x" --strip-components=1
  else
    tar -xzf "$tmp/swift.tgz" -C "$tmp/x" --strip-components=1
  fi
  mkdir -p "$(dirname "$dest")"
  rm -rf "$dest.new"; mv "$tmp/x" "$dest.new"; rm -rf "$dest"; mv "$dest.new" "$dest"
  bin="$dest/usr/bin"
  have "$bin" || { echo "::error::ensure-swift: $bin/swift is not Swift ${SWIFT_VERSION}" >&2; exit 1; }
fi

[ -n "${GITHUB_PATH:-}" ] && echo "$bin" >> "$GITHUB_PATH"
"$bin/swift" --version >&2
echo "$bin"
