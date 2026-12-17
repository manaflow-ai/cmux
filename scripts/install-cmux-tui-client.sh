#!/usr/bin/env bash
# Installs the cmux-tui binary into an app bundle as Contents/Resources/bin/cmux, the
# cmux CLI, with bin/cmux-tui and bin/acpmux as relative symlinks to it (the binary
# picks its program from argv[0]; plans/cmux-next/cli.md). When the manifest publishes
# cmux-tui-app-host-<target>, the app host goes to Contents/Resources/bin/cmux-app-host,
# where the daemon looks for it; cmux-tui-cloud-server-<target> (the first-party Cloud
# app server, cmux/cloud) goes beside it as bin/cmux-cloud-plugin (never bin/cmux-cloud: that is the
# cmux Cloud CLI people type, and bin/ is first on PATH in cmux terminals; CMUX-938). The app carries the exact client that talks to cmux
# Cloud machines, so the Machines panel needs no separate install.
# cmux-tui-browser-host-<target> goes beside bin/cmux as bin/cmux-browser-host, where
# the daemon looks for it (the sibling of its own executable), but only once
# scripts/cmux-next/notices/bundle-map.json maps that path: release and nightly
# bundles fail check_bundle_notices.py on an unmapped Mach-O, and the map's test
# requires its THIRD_PARTY_LICENSES.md section. Until then it is not installed.
# cmux-tui-host-<target> (the slim terminal host) goes beside bin/cmux as
# bin/cmux-tui-host: a macOS daemon runs every terminal host from it when it
# reports the daemon's build, else from a copy of bin/cmux.
# cmux-tui-holder-<target> (the terminal holder, std and libc only) goes beside
# bin/cmux as bin/cmux-holder: the daemon starts every terminal holder from a
# content-addressed copy of it, else runs the holder built into cmux-tui-host.
# cmux-tui-launch-preread-<target> (the optional login-time pre-read) goes beside
# bin/cmux as bin/cmux-launch-preread. Older manifests without it install none.
# cmux-tui-agent-screen-detection-<target> (the agent screen-detection plugin,
# GPL-3.0-or-later AND Apache-2.0) goes beside bin/cmux as
# bin/cmux-agent-screen-detection, the exact name the daemon runs by default
# from beside its own (symlink-resolved) executable. Like the browser host, it is
# installed only while bundle-map.json maps that path; a build that publishes
# none installs none.
#
# When the installed cmux runs a companion by argv[0] (link-folded-hosts.sh
# --list: the app host, the browser host, the screen-detection plugin, the
# Cloud server), its bin/ name is a relative link to cmux instead, and its
# artifact is not fetched.
# The build comes from the artifacts manifest the cmux-tui-artifacts workflow publishes
# (rolling `latest` by default; a commit-addressed manifest pins one build). Both
# darwin slices are downloaded, sha256-verified against the manifest, and lipo'd into
# one universal binary by default. --arch selects one slice for a native dev build.
# Downloads are cached per commit under CMUX_TUI_CLIENT_CACHE.
#
#   scripts/install-cmux-tui-client.sh <app-path> [--manifest-url <url>] [--cache-dir <dir>]
#     [--expected-commit <sha>] [--require-capability <name>]... [--require-acpmux]
#     [--release-tree-key <key>] (verify each release slice and write cmux-tui.version)
#     [--require-companions] [--arch <native|arm64|x86_64|universal>]
#     [--attest-signer-workflow <owner/repo/.github/workflows/name.yml>] [--allow-unattested]
#
# Every remote install authenticates the downloaded manifest before any value in it is
# trusted: `gh attestation verify` must find a Sigstore build-provenance attestation for
# the manifest bytes, signed by the publishing workflow in its repository (default
# manaflow-ai/cmux/.github/workflows/cmux-tui-artifacts.yml; override with
# --attest-signer-workflow) and, with --expected-commit, built from that source commit.
# The manifest's sha256 pins then cover the binaries, so an artifact host cannot
# substitute a build. Only --allow-unattested skips this, for local development on a
# machine without an authenticated gh; CI never passes it. A CMUX_TUI_CLIENT_LOCAL
# binary is not downloaded and is not subject to it.
#
# acpmux is linked into the same binary, so bin/acpmux needs no separate download.
# Builds from before that lack it: `bin/acpmux --version` then does not identify as
# acpmux, which is a warning, or an error with --require-acpmux.
#
# Env: CMUX_TUI_CLIENT_MANIFEST_URL overrides the manifest, CMUX_TUI_CLIENT_LOCAL points at
# a prebuilt binary to install instead of downloading (offline/dev builds).
# CMUX_TUI_CLIENT_DOWNLOAD_ATTEMPTS (default 5), CMUX_TUI_CLIENT_DOWNLOAD_STALL_SECONDS
# (default 60) below CMUX_TUI_CLIENT_DOWNLOAD_MIN_BYTES_PER_SECOND (default 65536)
# and CMUX_TUI_CLIENT_DOWNLOAD_MAX_SECONDS (default 600) bound each download
# attempt and its total retry budget.
# The attestation is first verified offline from the Sigstore bundle the publisher
# uploads beside the manifest (CMUX_TUI_ATTEST_BUNDLE_BASE, default
# <manifest origin>/cmux-tui-attestations, holds sha256-<manifest digest>.sigstore.json);
# a bundle that verified is cached on the host (CMUX_TUI_ATTESTATION_CACHE, default
# ~/Library/Caches/cmux/cmux-tui-attestations) and checked first next time. With no
# bundle, or one that does not verify, it asks GitHub's attestations API, and on a
# rate limit reads the same bundles without the token before waiting.
# CMUX_TUI_ATTEST_RATE_LIMIT_RETRIES (default 9) retries rate-limited `gh attestation verify`
# before failing with a rate-limit error; CMUX_TUI_ATTEST_RETRY_DELAY_SECONDS (default 60)
# is the first wait, doubling to a 600 s cap: 65 minutes in total, past GitHub's hourly reset.
# --arch selects downloaded slices only; the local override is copied unchanged
# and still checked with remote-probe and any required capabilities.
set -euo pipefail

usage() { sed -n '2,40p' "$0"; }

APP_PATH=""
MANIFEST_URL="${CMUX_TUI_CLIENT_MANIFEST_URL:-https://files.cmux.com/cmux-tui/latest/manifest.json}"
CACHE_DIR="${CMUX_TUI_CLIENT_CACHE:-$HOME/Library/Caches/cmux/cmux-tui-client}"
EXPECTED_COMMIT=""
RELEASE_TREE_KEY=""
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ARCH="universal"
ATTEST_SIGNER_WORKFLOW="manaflow-ai/cmux/.github/workflows/cmux-tui-artifacts.yml"
ALLOW_UNATTESTED=0
REQUIRE_ACPMUX=0
REQUIRE_COMPANIONS=0
REQUIRED_CAPABILITIES=()
while (( $# )); do
  case "$1" in
    --manifest-url) shift; MANIFEST_URL="${1:?--manifest-url needs a value}" ;;
    --cache-dir) shift; CACHE_DIR="${1:?--cache-dir needs a value}" ;;
    --arch) shift; ARCH="${1:?--arch needs a value}" ;;
    --release-tree-key) shift; RELEASE_TREE_KEY="${1:?--release-tree-key needs a value}" ;;
    --expected-commit) shift; EXPECTED_COMMIT="${1:?--expected-commit needs a value}" ;;
    --attest-signer-workflow) shift; ATTEST_SIGNER_WORKFLOW="${1:?--attest-signer-workflow needs a value}" ;;
    --allow-unattested) ALLOW_UNATTESTED=1 ;;
    --require-acpmux) REQUIRE_ACPMUX=1 ;;
    --require-companions) REQUIRE_COMPANIONS=1 ;;
    --require-capability) shift; REQUIRED_CAPABILITIES+=("${1:?--require-capability needs a value}") ;;
    -h|--help) usage; exit 0 ;;
    -*) echo "unknown option: $1" >&2; usage >&2; exit 64 ;;
    *) APP_PATH="$1" ;;
  esac
  shift
done
if [[ -n "$RELEASE_TREE_KEY" ]]; then
  if [[ ! "$RELEASE_TREE_KEY" =~ ^[0-9a-f]{40}$ || ! "$EXPECTED_COMMIT" =~ ^[0-9a-f]{40}$ ||
        "$ALLOW_UNATTESTED" != 0 || -n "${CMUX_TUI_CLIENT_LOCAL:-}" ]]; then
    echo "error: --release-tree-key requires an attested download with a pinned commit and tree key" >&2
    exit 1
  fi
  case "$MANIFEST_URL" in
    */"$EXPECTED_COMMIT"/manifest.json|*/"$EXPECTED_COMMIT"/manifest-universal.json) ;;
    *) echo "error: unexpected release manifest URL: $MANIFEST_URL" >&2; exit 1 ;;
  esac
fi
# uname reports the process architecture under Rosetta. Prefer the Apple
# Silicon hardware capability, matching build-ghostty-cli-helper.sh.
if [[ "$ARCH" == native ]]; then
  ARCH="$(uname -m)"
  case "$ARCH" in
    aarch64) ARCH=arm64 ;;
    x86_64)
      if [[ "$(sysctl -in hw.optional.arm64 2>/dev/null || true)" == 1 ]]; then
        ARCH=arm64
      fi
      ;;
  esac
fi
case "$ARCH" in
  arm64|x86_64|universal) ;;
  *) echo "error: unsupported cmux-tui architecture '$ARCH' (expected native, arm64, x86_64, or universal)" >&2; exit 64 ;;
esac
[[ -n "$APP_PATH" && -d "$APP_PATH/Contents" ]] || { echo "error: app bundle not found at '${APP_PATH:-<missing>}'" >&2; exit 1; }
[[ "$ATTEST_SIGNER_WORKFLOW" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+/\.github/workflows/[A-Za-z0-9._-]+\.ya?ml$ ]] || {
  echo "error: --attest-signer-workflow must look like owner/repo/.github/workflows/name.yml: $ATTEST_SIGNER_WORKFLOW" >&2
  exit 64
}
DEST_DIR="$APP_PATH/Contents/Resources/bin"
DEST="$DEST_DIR/cmux"
ALIASES=(cmux-tui acpmux)
mkdir -p "$DEST_DIR"

sha256_of() { shasum -a 256 "$1" | awk '{print $1}'; }

# The GitHub token's installation quota is shared by every workflow in the
# repository; once it is spent (HTTP 403 "API rate limit exceeded for
# installation"), `gh attestation verify` cannot list the manifest's attestations.
# The attestations of a public repository are also readable without a token, on
# the runner address's own budget, so fetch the Sigstore bundles that way and
# verify each one offline with `gh attestation verify --bundle`. That checks the
# same signer, repository and source commit against the Sigstore trust root as the
# API lookup (which fetches these same bundles), so it admits nothing the lookup
# would refuse; any failure here falls back to waiting out the quota.
verify_attestation_bundles_anonymously() { # <owner/repo> <verify args...>
  local repo="$1"; shift
  local digest listing api="${GITHUB_API_URL:-https://api.github.com}" bundle n=0 i
  digest="$(sha256_of "$MANIFEST")"
  listing="$MANIFEST.attestations.json"
  rm -f "$listing" "$MANIFEST".anon-*.sigstore.json
  if ! curl --proto '=https' --tlsv1.2 -fsS --connect-timeout 10 --max-time 60 \
      -A cmux-tui-installer -H 'Accept: application/vnd.github+json' \
      -o "$listing" "$api/repos/$repo/attestations/sha256:$digest"; then
    rm -f "$listing"
    echo "warning: the unauthenticated attestation read failed too; waiting out the quota" >&2
    return 1
  fi
  n="$(python3 -c '
import json, sys
attestations = json.load(open(sys.argv[1])).get("attestations") or []
count = 0
for attestation in attestations:
    if isinstance(attestation.get("bundle"), dict):
        json.dump(attestation["bundle"], open(f"{sys.argv[2]}-{count}.sigstore.json", "w"))
        count += 1
print(count)
' "$listing" "$MANIFEST.anon" 2>/dev/null)" || n=0
  [[ "$n" =~ ^[0-9]+$ ]] || n=0
  rm -f "$listing"
  for ((i = 0; i < n; i++)); do
    bundle="$MANIFEST.anon-$i.sigstore.json"
    if gh attestation verify "$MANIFEST" --bundle "$bundle" "$@" >&2; then
      rm -f "$MANIFEST".anon-*.sigstore.json
      echo "cmux-tui manifest attestation verified offline from a bundle read without the rate-limited token" >&2
      return 0
    fi
  done
  rm -f "$MANIFEST".anon-*.sigstore.json
  echo "warning: no attestation bundle read without the token verified ($n read); waiting out the quota" >&2
  return 1
}

# Fail closed: without a valid attestation nothing from the manifest is used, so
# no binary it names is downloaded or executed.
#
# The Sigstore bundle is checked offline first (`gh attestation verify --bundle`
# reads no GitHub API), so concurrent nightlies do not drain the App
# installation quota: run 45583224796 failed all three legs on "API rate limit
# exceeded for installation" while 7+ nightlies ran at once. Bundles come from,
# in order: the attestation cache (keyed by manifest sha256; a bundle is still
# verified every time, so a bad cache entry only falls through), the
# digest-keyed bundle cmux-tui-artifacts.yml publishes under
# cmux-tui-attestations/, then one API lookup whose bundle is cached for the next install.
ATTESTATION_CACHE="${CMUX_TUI_ATTESTATION_CACHE:-$HOME/Library/Caches/cmux/cmux-tui-attestations}"
ATTEST_ARGS=()
attest_args() {
  local repo="${ATTEST_SIGNER_WORKFLOW%%/.github/*}"
  ATTEST_ARGS=(--repo "$repo" --signer-workflow "$ATTEST_SIGNER_WORKFLOW")
  [[ -n "$EXPECTED_COMMIT" ]] && ATTEST_ARGS+=(--source-digest "$EXPECTED_COMMIT")
  return 0
}
verify_bundle_offline() { # <bundle>
  [[ -s "$1" ]] || return 1
  gh attestation verify "$MANIFEST" --bundle "$1" "${ATTEST_ARGS[@]}" >/dev/null 2>&1
}
cache_bundle() { # <source> <dest>
  mkdir -p "$ATTESTATION_CACHE" 2>/dev/null || return 0
  local tmp
  tmp="$(mktemp "$ATTESTATION_CACHE/bundle.XXXXXX" 2>/dev/null)" || return 0
  if cp "$1" "$tmp" 2>/dev/null && mv -f "$tmp" "$2" 2>/dev/null; then return 0; fi
  rm -f "$tmp"
  return 0
}
# Keep the bundle the API lookup just verified, so the next install of this
# manifest on this host reads no API. Best effort: any failure only skips it,
# and the cached bundle is verified again before every use.
save_verified_bundle() { # <verify-json> <dest>
  local bundle="$1.bundle"
  if python3 -c '
import json, sys
bundle = json.load(open(sys.argv[1]))[0]["attestation"]["bundle"]
if not isinstance(bundle, dict):
    raise SystemExit(1)
json.dump(bundle, open(sys.argv[2], "w"))
' "$1" "$bundle" 2>/dev/null; then
    cache_bundle "$bundle" "$2"
  fi
  rm -f "$bundle"
  return 0
}
verify_manifest_attestation() {
  command -v gh >/dev/null 2>&1 || {
    echo "error: verifying the cmux-tui manifest attestation needs the GitHub CLI (gh); pass --allow-unattested only for local development" >&2
    exit 1
  }
  attest_args
  local digest cached published origin bundle_url
  digest="$(sha256_of "$MANIFEST")"
  cached="$ATTESTATION_CACHE/$digest.sigstore.json"
  if verify_bundle_offline "$cached"; then
    echo "cmux-tui manifest attestation verified offline from cached bundle $cached" >&2
    return 0
  fi
  # The publisher (cmux-tui-artifacts.yml, "Publish the manifest's Sigstore
  # bundle") uploads the bundle for the manifest's digest, write-once, to
  # <origin>/cmux-tui-attestations/sha256-<digest>.sigstore.json. One short try:
  # a commit published before bundles were is a plain 404. A missing or rejected
  # bundle falls through to the API lookup below, so a bundle never admits
  # anything the lookup would refuse.
  origin="${CMUX_TUI_ATTEST_BUNDLE_BASE:-$(printf '%s' "$MANIFEST_URL" | sed -E 's#^(https?://[^/]+)/.*#\1#')/cmux-tui-attestations}"
  bundle_url="$origin/sha256-$digest.sigstore.json"
  published="$MANIFEST.sigstore.json"
  rm -f "$published"
  if DOWNLOAD_ATTEMPTS=1 DOWNLOAD_MAX_SECONDS=60 download "$bundle_url" "$published" 0 2>/dev/null; then
    if verify_bundle_offline "$published"; then
      echo "cmux-tui manifest attestation verified offline from $bundle_url" >&2
      cache_bundle "$published" "$cached"
      rm -f "$published"
      return 0
    fi
    echo "warning: the published Sigstore bundle at $bundle_url did not verify; asking the GitHub attestations API instead" >&2
  fi
  rm -f "$published"
  # An exhausted GitHub API quota says nothing about the attestation, and
  # failing on it discards a signed nightly leg (run 37526635018). Retry only
  # that answer, with backoff (1, 2, 4, 8, then 10 minutes five times by
  # default: 65 minutes, past GitHub's hourly quota reset); any other failure
  # is a verdict and stays final. Before each wait, read the bundles without
  # the token (verify_attestation_bundles_anonymously): nightly run
  # 47736886324 (2026-12-07) sat 26 minutes in these waits with the
  # attestation readable all along.
  local delay="${CMUX_TUI_ATTEST_RETRY_DELAY_SECONDS:-60}"
  local max_delay=600
  local retries="${CMUX_TUI_ATTEST_RATE_LIMIT_RETRIES:-9}"
  local retries_left="$retries"
  local output status json="$MANIFEST.verify.json"
  while :; do
    status=0
    output="$(gh attestation verify "$MANIFEST" "${ATTEST_ARGS[@]}" --format json 2>&1 >"$json")" || status=$?
    [[ -n "$output" ]] && printf '%s\n' "$output" >&2
    if [[ $status -eq 0 ]]; then
      save_verified_bundle "$json" "$cached"
      rm -f "$json"
      return 0
    fi
    if [[ "$output" == *"rate limit"* ]] && verify_attestation_bundles_anonymously "${ATTEST_SIGNER_WORKFLOW%%/.github/*}" "${ATTEST_ARGS[@]}"; then
      rm -f "$json"
      return 0
    fi
    if [[ "$output" == *"rate limit"* ]] && (( retries_left > 0 )); then
      echo "cmux-tui attestation lookup was rate-limited; retrying in ${delay}s ($retries_left retries left)" >&2
      sleep "$delay"
      retries_left=$((retries_left - 1))
      delay=$((delay * 2 > max_delay ? max_delay : delay * 2))
      continue
    fi
    rm -f "$json"
    if [[ "$output" == *"rate limit"* ]]; then
      echo "error: the GitHub API rate limit did not reset after $retries retries, so the cmux-tui manifest attestation at $MANIFEST_URL could not be checked; retry the install later" >&2
      exit 1
    fi
    echo "error: no valid build-provenance attestation for the cmux-tui manifest at $MANIFEST_URL (signer $ATTEST_SIGNER_WORKFLOW)" >&2
    exit 1
  done
}

PROBE=""
verify_probe() {
  local probe capability
  probe="$("$DEST" remote-probe --json 2>/dev/null || true)"
  PROBE="$probe"
  [[ "$probe" == *'"app":"cmux-tui"'* ]] || {
    echo "error: installed binary does not probe as cmux-tui: $probe" >&2
    exit 1
  }
  # Bash 3.2 treats an empty array as unset under nounset. Expand no arguments
  # when there are no requirements, while preserving each supplied capability.
  for capability in ${REQUIRED_CAPABILITIES[@]+"${REQUIRED_CAPABILITIES[@]}"}; do
    if ! python3 - "$capability" "$probe" <<'PY'
import json
import sys

capability = sys.argv[1]
probe = json.loads(sys.argv[2])
raise SystemExit(0 if capability in probe.get("capabilities", []) else 1)
PY
    then
      echo "error: required cmux-tui capability is missing: $capability" >&2
      exit 1
    fi
  done
}

# Remove first: overwriting a signed Mach-O in place keeps the kernel's cached
# code signature for the old inode and the new binary dies with SIGKILL. The
# aliases are relative symlinks so the bundle stays relocatable and codesign
# treats them as links, not second copies.
install_binary() {
  local name
  rm -f "$DEST"
  install -m 755 "$1" "$DEST"
  for name in "${ALIASES[@]}"; do
    rm -rf "${DEST_DIR:?}/$name"
    ln -s cmux "$DEST_DIR/$name"
  done
  # The Cloud server's name before CMUX-938, a link or a copy: never leave it on PATH.
  rm -f "$DEST_DIR/cmux-cloud"
}

# acpmux is linked into the binary; bin/acpmux runs it through argv[0].
check_acpmux() {
  local version
  version="$("$DEST_DIR/acpmux" --version 2>/dev/null || true)"
  [[ "$version" == acpmux\ * ]] && return 0
  if (( REQUIRE_ACPMUX )); then
    echo "error: installed binary does not run acpmux through bin/acpmux: $version" >&2
    exit 1
  fi
  echo "warning: installed binary does not run acpmux through bin/acpmux ($version); the agent chat pane falls back to acpmux on PATH" >&2
}

# The companions this bundle may carry: the browser host and the agent
# screen-detection plugin only while their license notices are mapped (see the
# header).
COMPANIONS=(cmux-app-host cmux-cloud-plugin cmux-tui-host cmux-holder cmux-launch-preread)
BUNDLE_MAP="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/cmux-next/notices/bundle-map.json"
bundle_map_has() { # <installed name>
  python3 -c 'import json,sys; sys.exit(0 if any(e.get("path") == "Contents/Resources/bin/" + sys.argv[2] for e in json.load(open(sys.argv[1]))["entries"]) else 1)' "$BUNDLE_MAP" "$1" 2>/dev/null
}
if bundle_map_has cmux-browser-host; then
  COMPANIONS+=(cmux-browser-host)
  SHIP_BROWSER_HOST=1
else
  SHIP_BROWSER_HOST=0
  echo "note: bin/cmux-browser-host is not installed: $BUNDLE_MAP does not map it (no license notices yet)"
fi
if bundle_map_has cmux-agent-screen-detection; then
  COMPANIONS+=(cmux-agent-screen-detection)
  SHIP_SCREEN_DETECTION=1
else
  SHIP_SCREEN_DETECTION=0
  echo "note: bin/cmux-agent-screen-detection is not installed: $BUNDLE_MAP does not map it (no license notices yet)"
fi

# The companions bin/cmux runs by argv[0] when the installed client carries
# them (link-folded-hosts.sh --list, CMUX-570: the browser host, the app host,
# the screen-detection plugin, the Cloud server) become links to cmux, like
# cmux-tui and acpmux, and no copy is fetched. folded_hosts names them after
# fold_hosts; a client from before a fold folds none of that program.
folded_hosts=()
fold_hosts() {
  local name carried
  folded_hosts=()
  carried=" $("$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/cmux-next/link-folded-hosts.sh" --list "$DEST" | tr '\n' ' ') "
  for name in "${COMPANIONS[@]}"; do
    [[ "$carried" == *" $name "* ]] && folded_hosts+=("$name")
  done
  (( ${#folded_hosts[@]} )) || return 0
  "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/cmux-next/link-folded-hosts.sh" "$DEST_DIR" "${folded_hosts[@]}"
}
is_folded() { [[ " ${folded_hosts[*]:-} " == *" $1 "* ]]; }

if [[ -n "${CMUX_TUI_CLIENT_LOCAL:-}" ]]; then
  [[ -f "$CMUX_TUI_CLIENT_LOCAL" ]] || { echo "error: CMUX_TUI_CLIENT_LOCAL not found: $CMUX_TUI_CLIENT_LOCAL" >&2; exit 1; }
  install_binary "$CMUX_TUI_CLIENT_LOCAL"
  # A local client brings its app host and app servers when they sit beside it.
  rm -f "$DEST_DIR/cmux-browser-host" "$DEST_DIR/cmux-agent-screen-detection"
  fold_hosts
  for companion in "${COMPANIONS[@]}"; do
    is_folded "$companion" && continue
    rm -f "$DEST_DIR/$companion"
    if [[ -f "$(dirname "$CMUX_TUI_CLIENT_LOCAL")/$companion" ]]; then
      install -m 755 "$(dirname "$CMUX_TUI_CLIENT_LOCAL")/$companion" "$DEST_DIR/$companion"
    elif [[ "$companion" == cmux-cloud-plugin && -f "$(dirname "$CMUX_TUI_CLIENT_LOCAL")/cmux-cloud" && ! -L "$(dirname "$CMUX_TUI_CLIENT_LOCAL")/cmux-cloud" ]]; then
      # A client set whose producer stages the Cloud server by its Cargo name (the fleet
      # recipes). Not a link: a bundle's bin/cmux-cloud from before CMUX-938 links to its cmux.
      install -m 755 "$(dirname "$CMUX_TUI_CLIENT_LOCAL")/cmux-cloud" "$DEST_DIR/$companion"
    fi
  done
  verify_probe
  check_acpmux
  "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/cmux-next/write-daemon-capabilities.sh" "$DEST_DIR"
  echo "Installed local cmux-tui client at $DEST"
  exit 0
fi

# A dead HTTP/2 stream holds a transfer open until the server resets it, which
# took twenty minutes per attempt on a Release job, and curl's own --retry
# reuses that connection. Bound each attempt by progress and the whole
# download by a total budget. Each retry resumes a partial slice with a fresh
# curl process, so a slow but moving download can finish without hanging the
# release job forever. The floor is a trickle, not only a dead stream: at
# 1 KiB/s, files.cmux.com serving a 202 MB slice at 6 KB/s kept one attempt
# alive for the whole 600 s budget (nightly run 42675465011). At 64 KiB/s for
# 60 s such an attempt ends and resumes on a new connection; a healthy fetch
# runs at megabytes per second.
DOWNLOAD_ATTEMPTS="${CMUX_TUI_CLIENT_DOWNLOAD_ATTEMPTS:-5}"
DOWNLOAD_STALL_SECONDS="${CMUX_TUI_CLIENT_DOWNLOAD_STALL_SECONDS:-60}"
DOWNLOAD_MAX_SECONDS="${CMUX_TUI_CLIENT_DOWNLOAD_MAX_SECONDS:-600}"
DOWNLOAD_MIN_BYTES_PER_SECOND="${CMUX_TUI_CLIENT_DOWNLOAD_MIN_BYTES_PER_SECOND:-65536}"
for budget in CMUX_TUI_CLIENT_DOWNLOAD_ATTEMPTS="$DOWNLOAD_ATTEMPTS" \
  CMUX_TUI_CLIENT_DOWNLOAD_STALL_SECONDS="$DOWNLOAD_STALL_SECONDS" \
  CMUX_TUI_CLIENT_DOWNLOAD_MAX_SECONDS="$DOWNLOAD_MAX_SECONDS" \
  CMUX_TUI_CLIENT_DOWNLOAD_MIN_BYTES_PER_SECOND="$DOWNLOAD_MIN_BYTES_PER_SECOND"; do
  [[ "${budget#*=}" =~ ^[1-9][0-9]*$ ]] \
    || { echo "error: ${budget%%=*} must be a positive integer, got '${budget#*=}'" >&2; exit 64; }
done
download() { # <url> <output> [resume]
  local url="$1" output="$2" resume="${3:-1}"
  local attempt=1
  local deadline=$((SECONDS + DOWNLOAD_MAX_SECONDS))
  while :; do
    local remaining=$((deadline - SECONDS))
    if (( remaining <= 0 )); then
      echo "error: download budget exceeded for $url after $attempt attempts" >&2
      (( resume )) || rm -f "$output"
      return 1
    fi
    local -a curl_args=(
      --proto '=https' --tlsv1.2 -fsSL
      --connect-timeout 30
      --max-time "$remaining"
      --speed-limit "$DOWNLOAD_MIN_BYTES_PER_SECOND" --speed-time "$DOWNLOAD_STALL_SECONDS"
    )
    (( resume )) && curl_args+=(--continue-at -)
    local status=0
    local http_code_file="$output.http-code"
    local http_code=""
    rm -f "$http_code_file"
    curl "${curl_args[@]}" --write-out '%{http_code}' "$url" -o "$output" >"$http_code_file" || status=$?
    http_code="$(cat "$http_code_file" 2>/dev/null || true)"
    rm -f "$http_code_file"
    [[ "$http_code" =~ ^[0-9]{3}$ ]] || http_code=""
    if (( status == 0 )); then
      return 0
    fi
    # A rejected range leaves an invalid partial behind. curl reports both
    # range errors as 33 and an HTTP 416 response as 22 with a write-out code.
    # Preserve the partial for transient HTTP failures such as 503 so a later
    # attempt can resume it within the remaining budget.
    if (( resume )) && (( status == 33 || http_code == 416 )); then rm -f "$output"; fi
    if (( attempt >= DOWNLOAD_ATTEMPTS )); then
      echo "error: could not download $url after $attempt attempts" >&2
      (( resume )) || rm -f "$output"
      return 1
    fi
    attempt=$((attempt + 1))
    local backoff=3
    remaining=$((deadline - SECONDS))
    (( backoff > remaining )) && backoff=$remaining
    (( backoff > 0 )) && sleep "$backoff"
  done
}

mkdir -p "$CACHE_DIR"
MANIFEST="$CACHE_DIR/manifest.$(printf '%s' "$MANIFEST_URL" | shasum -a 256 | cut -c1-12).json"
MANIFEST_TMP="$(mktemp "$CACHE_DIR/manifest.XXXXXX")"
trap 'rm -f "$MANIFEST_TMP"' EXIT
download "$MANIFEST_URL" "$MANIFEST_TMP" 0
mv -f "$MANIFEST_TMP" "$MANIFEST"
trap - EXIT
if [[ ( "$ARCH" == universal || "$ARCH" == x86_64 ) && "$MANIFEST_URL" == */manifest.json ]] &&
    ! python3 -c 'import json,re,sys; v=(json.load(open(sys.argv[1])).get("binaries") or {}).get("cmux-tui-x86_64-apple-darwin",""); sys.exit(0 if isinstance(v,str) and re.fullmatch(r"[0-9a-f]{64}", v) else 1)' "$MANIFEST" 2>/dev/null; then
  UNIV_URL="${MANIFEST_URL%/manifest.json}/manifest-universal.json"
  UNIV_TMP="$(mktemp "$CACHE_DIR/manifest-univ.XXXXXX")"
  if DOWNLOAD_ATTEMPTS=1 DOWNLOAD_MAX_SECONDS=60 download "$UNIV_URL" "$UNIV_TMP" 0 2>/dev/null; then
    MANIFEST_URL="$UNIV_URL"
    MANIFEST="$CACHE_DIR/manifest.$(printf '%s' "$MANIFEST_URL" | shasum -a 256 | cut -c1-12).json"
    mv -f "$UNIV_TMP" "$MANIFEST"
    echo "note: using universal supplement manifest $MANIFEST_URL" >&2
  else
    rm -f "$UNIV_TMP"
  fi
fi
if (( ALLOW_UNATTESTED )); then
  echo "warning: installing an unattested cmux-tui manifest from $MANIFEST_URL (--allow-unattested)" >&2
else
  verify_manifest_attestation
fi
COMMIT="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["commit"])' "$MANIFEST")"
[[ "$COMMIT" =~ ^[0-9a-f]{40}$ ]] || { echo "error: manifest at $MANIFEST_URL has no commit" >&2; exit 1; }
if [[ -n "$EXPECTED_COMMIT" && "$COMMIT" != "$EXPECTED_COMMIT" ]]; then
  echo "error: cmux-tui manifest commit mismatch (expected $EXPECTED_COMMIT, got $COMMIT)" >&2
  exit 1
fi
BASE="${MANIFEST_URL%/manifest-universal.json}"
BASE="${BASE%/manifest.json}"
# The rolling latest/ prefix is rewritten on every main push, so a slice fetched
# a moment after the manifest can belong to a newer build and fail its checksum.
# The publisher also stores every build under its commit, immutably; fetch the
# slices from there whenever the manifest came from the rolling prefix.
if [[ "$BASE" == */latest ]]; then
  BASE="${BASE%/latest}/$COMMIT"
fi
BUILD_DIR="$CACHE_DIR/$COMMIT"
mkdir -p "$BUILD_DIR"

fetch_slice() { # <artifact-name> -> path
  local name="$1" want got out
  want="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["binaries"].get(sys.argv[2], ""))' "$MANIFEST" "$name")"
  [[ "$want" =~ ^[0-9a-f]{64}$ ]] || { echo "error: manifest lacks $name" >&2; exit 1; }
  out="$BUILD_DIR/$name"
  if [[ -f "$out" ]] && [[ "$(sha256_of "$out")" == "$want" ]]; then
    printf '%s' "$out"; return
  fi
  download "$BASE/$name" "$out.tmp" || exit 1
  got="$(sha256_of "$out.tmp")"
  [[ "$got" == "$want" ]] || { echo "error: sha256 mismatch for $name (want $want, got $got)" >&2; rm -f "$out.tmp"; exit 1; }
  mv -f "$out.tmp" "$out"
  printf '%s' "$out"
}

# RCs can republish byte-identical Darwin slices built at different commits
# without an adoptedFrom field. A version string is only a lookup hint. Require
# an independently attested pin for that exact architecture and digest, and
# recompute the producer's tree key. Never replace the release manifest.
verify_release_slice() (
  set -euo pipefail
  local artifact="$1" slice="$2" producer expected name digest actual
  work="$(mktemp -d "$CACHE_DIR/release-slice.XXXXXX")"
  trap 'rm -rf "$work"' EXIT
  # Probe each original slice, never just the host half of a fat binary.
  # The installer's cache stores non-executable downloads by artifact name.
  install -m 755 "$slice" "$work/cmux-tui"
  producer="$("$work/cmux-tui" --version | python3 -I -c '
import re, sys
line = sys.stdin.readline().strip()
match = re.match(r"^cmux(?:-tui)? [^()]+ \(([0-9a-f]{40})[;)]", line)
if not match:
    sys.exit(f"error: cannot identify cmux-tui producer in {line!r}")
print(match[1])')"
  digest="$(sha256_of "$slice")"
  expected="$(python3 -I - "$MANIFEST" "$artifact" "$digest" "$RELEASE_TREE_KEY" <<'PY'
import json, sys
path, name, digest, key = sys.argv[1:]
with open(path) as f:
    manifest = json.load(f)
if manifest["binaries"].get(name) != digest:
    sys.exit(f"error: release manifest digest mismatch for {name}")
if "adoptedFrom" in manifest:
    adoption = manifest["adoptedFrom"]
    if not isinstance(adoption, dict) or adoption.get("treeKey") != key or not adoption.get("commit"):
        sys.exit(f"error: invalid adoption for {name} and tree {key}")
    print(adoption["commit"])
PY
)"
  if [[ -n "$expected" && "$expected" != "$producer" ]]; then
    echo "error: $artifact reports $producer but the verified manifest adopts $expected" >&2
    exit 1
  fi
  if [[ "$producer" == "$COMMIT" || "$producer" == "$expected" ]]; then
    echo "$producer"
    exit 0
  fi

  echo "Checking $artifact from $producer against tree $RELEASE_TREE_KEY and sha256 $digest" >&2
  # Shallow release checkouts normally lack the original producer.
  local key_script="$SCRIPT_DIR/ci/cmux_tui_tree_key.py"
  if ! actual="$(python3 "$key_script" --version v2 "$producer" 2>/dev/null)"; then
    local depth=()  # --depth only in an already-shallow checkout, so a full clone stays full
    [[ "$(git -C "$SCRIPT_DIR/.." rev-parse --is-shallow-repository 2>/dev/null)" == true ]] && depth=(--depth=1)
    git -C "$SCRIPT_DIR/.." fetch -q --no-tags --no-write-fetch-head --no-recurse-submodules \
      ${depth[@]+"${depth[@]}"} --filter=blob:none origin "$producer" >&2
    actual="$(python3 "$key_script" --version v2 "$producer")"
  fi
  [[ "$actual" == "$RELEASE_TREE_KEY" ]] || {
    echo "error: $artifact producer $producer has tree $actual, expected $RELEASE_TREE_KEY" >&2
    exit 1
  }
  # This function runs in a subshell. Bind the same attestation verifier to
  # the producer here without changing the installer's release commit or URL.
  EXPECTED_COMMIT="$producer"
  for name in manifest.json manifest-universal.json; do
    MANIFEST_URL="${BASE%/*}/$producer/$name"
    MANIFEST="$work/$name"
    DOWNLOAD_ATTEMPTS=1 DOWNLOAD_MAX_SECONDS=60 download "$MANIFEST_URL" "$MANIFEST" 0 || continue
    verify_manifest_attestation >&2
    if python3 -I - "$MANIFEST" "$producer" "$artifact" "$digest" <<'PY'
import json, sys
path, commit, name, digest = sys.argv[1:]
with open(path) as f:
    doc = json.load(f)
sys.exit(0 if doc.get("commit") == commit and "adoptedFrom" not in doc
         and doc.get("binaries", {}).get(name) == digest else 1)
PY
    then
      echo "Verified $artifact against $MANIFEST_URL" >&2
      echo "$producer"
      exit 0
    fi
  done
  echo "error: $artifact reports $producer, not commit $COMMIT. No matching attested producer digest for tree $RELEASE_TREE_KEY" >&2
  exit 1
)

ARM=""
X64=""
case "$ARCH" in
  arm64)
    CLIENT="$(fetch_slice cmux-tui-aarch64-apple-darwin)"
    VERIFY_ARCHS=(arm64)
    ;;
  x86_64)
    CLIENT="$(fetch_slice cmux-tui-x86_64-apple-darwin)"
    VERIFY_ARCHS=(x86_64)
    ;;
  universal)
    ARM="$(fetch_slice cmux-tui-aarch64-apple-darwin)"
    X64="$(fetch_slice cmux-tui-x86_64-apple-darwin)"
    CLIENT="$BUILD_DIR/cmux-tui-universal"
    if [[ -n "$RELEASE_TREE_KEY" || ! -f "$CLIENT" ]]; then
      lipo -create "$ARM" "$X64" -output "$CLIENT.tmp"
      mv -f "$CLIENT.tmp" "$CLIENT"
    fi
    VERIFY_ARCHS=(arm64 x86_64)
    ;;
esac
arm_producer=""
intel_producer=""
if [[ -n "$RELEASE_TREE_KEY" ]]; then
  if [[ "$ARCH" != x86_64 ]]; then
    arm_producer="$(verify_release_slice cmux-tui-aarch64-apple-darwin "${ARM:-$CLIENT}")"
  fi
  if [[ "$ARCH" != arm64 ]]; then
    intel_producer="$(verify_release_slice cmux-tui-x86_64-apple-darwin "${X64:-$CLIENT}")"
  fi
fi
install_binary "$CLIENT"
fold_hosts
# The app host (apps-v1) and the first-party app servers ship from the same build when
# the manifest has them. Older builds have none; then none is bundled (the app reports
# that it needs a newer cmux-tui, and the supervisor answers apps.server_missing).
manifest_has() {
  python3 -c 'import json,sys; sys.exit(0 if json.load(open(sys.argv[1]))["binaries"].get(sys.argv[2]) else 1)' "$MANIFEST" "$1"
}
# install_companion <artifact prefix> <installed name> [optional]: the slices --arch needs
# (both for universal, lipo'd like the client), sha256-verified by fetch_slice.
# An arm64 install needs no x86_64 slice: off main, cmux-tui-artifacts.yml
# publishes aarch64-apple-darwin only.
install_companion() {
  local prefix="$1" name="$2" optional="${3:-0}" dest="$DEST_DIR/$2" binary arm x64 arch has
  case "$ARCH" in
    arm64) manifest_has "$prefix-aarch64-apple-darwin" && has=1 || has=0 ;;
    x86_64) manifest_has "$prefix-x86_64-apple-darwin" && has=1 || has=0 ;;
    universal) { manifest_has "$prefix-aarch64-apple-darwin" && manifest_has "$prefix-x86_64-apple-darwin"; } && has=1 || has=0 ;;
  esac
  if [[ "$has" != 1 ]]; then
    rm -f "$dest"
    # --require-companions (the nightly bundle): required companions the build
    # lacks are an error, so an app without bin/cmux-app-host (every apps/ext
    # call answers apps.unavailable) never publishes. The login-time pre-read
    # is optional for compatibility with older manifests, though: those builds
    # legitimately install without bin/cmux-launch-preread.
    if (( REQUIRE_COMPANIONS && !optional )); then
      echo "error: cmux-tui ${COMMIT:0:10} publishes no $name for $ARCH, so the app would ship without bin/$name (--require-companions)" >&2
      exit 1
    fi
    echo "note: cmux-tui ${COMMIT:0:10} publishes no $name"
    return 0
  fi
  case "$ARCH" in
    arm64) binary="$(fetch_slice "$prefix-aarch64-apple-darwin")" ;;
    x86_64) binary="$(fetch_slice "$prefix-x86_64-apple-darwin")" ;;
    universal)
      arm="$(fetch_slice "$prefix-aarch64-apple-darwin")"
      x64="$(fetch_slice "$prefix-x86_64-apple-darwin")"
      binary="$BUILD_DIR/$name-universal"
      if [[ ! -f "$binary" ]]; then
        lipo -create "$arm" "$x64" -output "$binary.tmp"
        mv -f "$binary.tmp" "$binary"
      fi
      ;;
  esac
  rm -f "$dest"
  install -m 755 "$binary" "$dest"
  if [[ "$ARCH" == universal ]]; then
    # Only the arm64 slice is published signed (the linker signs arm64 ad hoc;
    # x86_64 it does not), so sign the installed copy as a whole, under its own
    # name: check-bundled-browser-host.sh refuses a companion that fails
    # codesign --verify. The shared cache stays as fetched. Release signing
    # (sign-cmux-bundle.sh) signs it again.
    codesign --force --sign - "$dest"
  fi
  for arch in "${VERIFY_ARCHS[@]}"; do lipo "$dest" -verify_arch "$arch"; done
}
is_folded cmux-app-host || install_companion cmux-tui-app-host cmux-app-host
is_folded cmux-cloud-plugin || install_companion cmux-tui-cloud-server cmux-cloud-plugin
install_companion cmux-tui-host cmux-tui-host
install_companion cmux-tui-holder cmux-holder
install_companion cmux-tui-launch-preread cmux-launch-preread 1
if [[ "$SHIP_BROWSER_HOST" == 1 ]]; then
  is_folded cmux-browser-host || install_companion cmux-tui-browser-host cmux-browser-host
else
  rm -f "$DEST_DIR/cmux-browser-host"
fi
if [[ "$SHIP_SCREEN_DETECTION" == 1 ]]; then
  is_folded cmux-agent-screen-detection || install_companion cmux-tui-agent-screen-detection cmux-agent-screen-detection
else
  rm -f "$DEST_DIR/cmux-agent-screen-detection"
fi
# One arch per invocation: some lipo builds (Xcode 27 beta 4) consume only one
# arch after -verify_arch and read the second as an extra input file, failing
# with "requires exactly one input file".
for arch in "${VERIFY_ARCHS[@]}"; do lipo "$DEST" -verify_arch "$arch"; done
verify_probe
check_acpmux
# bin/daemon-capabilities.json from the client just installed (a build from
# before `capabilities` leaves none, with a warning).
"$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/cmux-next/write-daemon-capabilities.sh" "$DEST_DIR"
# Bootstrap payloads share the signed client's exact build. End-user SSH hosts
# need neither Node/npm nor access to an artifact server, and the client verifies
# these hashes again before uploading the selected platform executable.
# A client reporting ssh-payload-download fetches the Linux builds itself from
# the same immutable commit prefix, once per platform into a local cache, and
# checks them against this manifest, so the app ships only their checksums
# (about 77 MiB less). A client reporting ssh-payload-macos-from-client uploads
# its own build, or its slice of this universal binary, to a Mac, and downloads
# only an architecture it lacks against the manifest's published pin, so the
# macOS payloads (about 77 MiB more) are not bundled either. Without them the
# signing step re-pins nothing and the published pins stay.
SSH_ARTIFACT_DIR="$DEST_DIR/cmux-tui-ssh"
mkdir -p "$SSH_ARTIFACT_DIR"
client_reports() {
  python3 -c 'import json,sys; raise SystemExit(0 if sys.argv[1] in json.loads(sys.argv[2]).get("capabilities", []) else 1)' "$1" "$PROBE"
}
SSH_TARGETS=()
if ! client_reports ssh-payload-macos-from-client; then
  SSH_TARGETS=(aarch64-apple-darwin)
  # Off main the build publishes no Intel Mac slice (cmux-tui-artifacts.yml).
  if manifest_has cmux-tui-x86_64-apple-darwin; then SSH_TARGETS+=(x86_64-apple-darwin); fi
fi
if ! client_reports ssh-payload-download; then
  SSH_TARGETS=(aarch64-unknown-linux-musl x86_64-unknown-linux-musl ${SSH_TARGETS[@]+"${SSH_TARGETS[@]}"})
fi
for target in ${SSH_TARGETS[@]+"${SSH_TARGETS[@]}"}; do
  artifact="$(fetch_slice "cmux-tui-$target")"
  install -m 644 "$artifact" "$SSH_ARTIFACT_DIR/cmux-tui-$target"
done
install -m 644 "$MANIFEST" "$SSH_ARTIFACT_DIR/manifest.json"
if [[ -n "$RELEASE_TREE_KEY" ]]; then
  "$SCRIPT_DIR/cmux-next/write-cmux-tui-version.sh" "$APP_PATH" "$COMMIT" "$RELEASE_TREE_KEY" \
    "${MANIFEST_URL##*/}" "$arm_producer" "$intel_producer"
fi
echo "Installed $ARCH cmux-tui client (commit ${COMMIT:0:10}) at $DEST"
