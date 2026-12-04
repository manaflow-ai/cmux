#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: scripts/build_remote_daemon_release_assets.sh \
  --version <app-version> \
  --release-tag <tag> \
  --repo <owner/repo> \
  --output-dir <dir> \
  [--asset-suffix <suffix>]

Builds cmuxd-remote release assets for the supported remote platforms and emits:
  cmuxd-remote-<goos>-<goarch>[-<suffix>]
  cmuxd-remote-checksums[-<suffix>].txt
  cmuxd-remote-manifest[-<suffix>].json
  cmuxd-remote-THIRD_PARTY_LICENSES[-<suffix>].txt  (Go std and Go module
      texts, scripts/remote_daemon_notices.py; a release asset beside the
      binaries, not in the manifest)

When --asset-suffix is provided, all output filenames and manifest download URLs
include the suffix, making each build's assets immutable (used by nightly builds
to avoid checksum mismatches when assets are overwritten by later builds).
EOF
}

VERSION=""
RELEASE_TAG=""
REPO=""
OUTPUT_DIR=""
ASSET_SUFFIX=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --version)
      VERSION="${2:-}"
      shift 2
      ;;
    --release-tag)
      RELEASE_TAG="${2:-}"
      shift 2
      ;;
    --repo)
      REPO="${2:-}"
      shift 2
      ;;
    --output-dir)
      OUTPUT_DIR="${2:-}"
      shift 2
      ;;
    --asset-suffix)
      ASSET_SUFFIX="${2:-}"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "error: unknown option $1" >&2
      usage
      exit 1
      ;;
  esac
done

if [[ -z "$VERSION" || -z "$RELEASE_TAG" || -z "$REPO" || -z "$OUTPUT_DIR" ]]; then
  echo "error: --version, --release-tag, --repo, and --output-dir are required" >&2
  usage
  exit 1
fi

if ! command -v go >/dev/null 2>&1; then
  echo "error: go is required to build cmuxd-remote release assets" >&2
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
DAEMON_ROOT="${REPO_ROOT}/daemon/remote"

# Every shipped build uses the exact Go named by the `toolchain` line of
# daemon/remote/go.mod: the Mac nightly and the HQ Linux nightly-next builder
# must produce the same bytes. GOTOOLCHAIN=local stops a silent switch to a
# downloaded Go; any other installed Go fails the build.
PINNED_GO="$(sed -n 's/^toolchain \(go[0-9][0-9.]*\)$/\1/p' "${DAEMON_ROOT}/go.mod")"
if [[ ! "$PINNED_GO" =~ ^go1\.[0-9]+\.[0-9]+$ ]]; then
  echo "error: daemon/remote/go.mod has no exact 'toolchain go1.N.P' line" >&2
  exit 1
fi
export GOTOOLCHAIN=local
# The build info records these; an environment value also overrides a
# `go env -w` file, so a runner image cannot change the bytes on one side.
export GOAMD64=v1 GOARM64=v8.0 GOFLAGS= GOEXPERIMENT=
ACTUAL_GO="$(go -C "$DAEMON_ROOT" env GOVERSION)"
if [[ "$ACTUAL_GO" != "$PINNED_GO" ]]; then
  echo "error: cmuxd-remote needs ${PINNED_GO} (daemon/remote/go.mod), but go is ${ACTUAL_GO}" >&2
  exit 1
fi
echo "cmuxd-remote Go: ${ACTUAL_GO}"
mkdir -p "$OUTPUT_DIR"
OUTPUT_DIR="$(cd "$OUTPUT_DIR" && pwd)"
rm -f "$OUTPUT_DIR"/cmuxd-remote-* "$OUTPUT_DIR"/cmuxd-remote-checksums.txt "$OUTPUT_DIR"/cmuxd-remote-manifest.json

DAEMON_GO_LDFLAGS="-s -w -X main.version=${VERSION}"
DAEMON_GO_BUILD_ARGS=(
  build
  -trimpath
  -buildvcs=false
  -ldflags "$DAEMON_GO_LDFLAGS"
)

SUFFIX_TAG=""
if [[ -n "$ASSET_SUFFIX" ]]; then
  SUFFIX_TAG="-${ASSET_SUFFIX}"
fi

CHECKSUMS_ASSET_NAME="cmuxd-remote-checksums${SUFFIX_TAG}.txt"
CHECKSUMS_PATH="${OUTPUT_DIR}/${CHECKSUMS_ASSET_NAME}"
MANIFEST_PATH="${OUTPUT_DIR}/cmuxd-remote-manifest${SUFFIX_TAG}.json"

TARGETS=(
  "darwin arm64"
  "darwin amd64"
  "linux arm64"
  "linux amd64"
)

: > "$CHECKSUMS_PATH"
ENTRIES_FILE="$(mktemp "${TMPDIR:-/tmp}/cmuxd-remote-entries.XXXXXX")"
trap 'rm -f "$ENTRIES_FILE"' EXIT
: > "$ENTRIES_FILE"

BUILD_PIDS=()
BUILD_LABELS=()
for target in "${TARGETS[@]}"; do
  read -r GOOS GOARCH < <(printf '%s\n' "$target")
  ASSET_NAME="cmuxd-remote-${GOOS}-${GOARCH}${SUFFIX_TAG}"
  OUTPUT_PATH="${OUTPUT_DIR}/${ASSET_NAME}"

  # Build into a temp path first, then rename (the binary content is the same
  # regardless of suffix, so we build once and move).
  BUILD_PATH="${OUTPUT_DIR}/cmuxd-remote-${GOOS}-${GOARCH}.build"
  GOOS="$GOOS" \
  GOARCH="$GOARCH" \
  CGO_ENABLED=0 \
  go -C "$DAEMON_ROOT" "${DAEMON_GO_BUILD_ARGS[@]}" \
    -o "$BUILD_PATH" \
    ./cmd/cmuxd-remote &
  BUILD_PIDS+=("$!")
  BUILD_LABELS+=("${GOOS}/${GOARCH}")
done

BUILD_FAILED=0
for index in "${!BUILD_PIDS[@]}"; do
  if ! wait "${BUILD_PIDS[$index]}"; then
    echo "error: cmuxd-remote build failed for ${BUILD_LABELS[$index]}" >&2
    BUILD_FAILED=1
  fi
done
if [[ "$BUILD_FAILED" -ne 0 ]]; then
  exit 1
fi

# Assemble checksums and manifest entries in stable target order after every
# parallel build succeeds. Parallel workers only write their own binary.
for target in "${TARGETS[@]}"; do
  read -r GOOS GOARCH < <(printf '%s\n' "$target")
  ASSET_NAME="cmuxd-remote-${GOOS}-${GOARCH}${SUFFIX_TAG}"
  OUTPUT_PATH="${OUTPUT_DIR}/${ASSET_NAME}"
  BUILD_PATH="${OUTPUT_DIR}/cmuxd-remote-${GOOS}-${GOARCH}.build"
  mv "$BUILD_PATH" "$OUTPUT_PATH"
  chmod 755 "$OUTPUT_PATH"
  SHA256="$(shasum -a 256 "$OUTPUT_PATH" | awk '{print $1}')"
  printf '%s  %s\n' "$SHA256" "$ASSET_NAME" >> "$CHECKSUMS_PATH"

  printf '%s\t%s\t%s\t%s\n' "$GOOS" "$GOARCH" "$ASSET_NAME" "$SHA256" >> "$ENTRIES_FILE"
done

python3 "$SCRIPT_DIR/generate_remote_daemon_release_manifest.py" \
  "$VERSION" \
  "$RELEASE_TAG" \
  "$REPO" \
  "$CHECKSUMS_ASSET_NAME" \
  "$CHECKSUMS_PATH" \
  "$MANIFEST_PATH" \
  "$ENTRIES_FILE"

python3 "$SCRIPT_DIR/verify_remote_daemon_release.py" \
  --manifest "$MANIFEST_PATH" --assets-dir "$OUTPUT_DIR"

# Third-party notices: the Go texts and the reviewed texts of every linked module.
python3 "$SCRIPT_DIR/remote_daemon_notices.py" generate \
  --daemon-root "$DAEMON_ROOT" \
  --out "${OUTPUT_DIR}/cmuxd-remote-THIRD_PARTY_LICENSES${SUFFIX_TAG}.txt"

echo "Built cmuxd-remote assets in ${OUTPUT_DIR}"
