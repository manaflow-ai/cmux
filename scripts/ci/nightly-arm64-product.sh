#!/usr/bin/env bash
# Identity-neutral arm64 cmux.app product reuse between nightly-next and rc/*
# (scripts/ci/nightly_arm64_product_reuse.py).
#
#   nightly-arm64-product.sh record   key this checkout and write manifest.json pointing to the
#                                     uploaded arm64 prebuilt/release archive; prints key= and
#                                     manifest= (both empty when nothing is recorded)
#   nightly-arm64-product.sh lookup   key this checkout, look up a trusted nightly-next arm64
#                                     record, unpack it into a staging dir; prints key=, hit=,
#                                     products_dir= (on hit) and reason= (on miss)
#
# Never fails the job on a reuse problem: a lookup error is a miss, and a record error records nothing.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
work="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/cmux-nightly-arm64-product"
products="${RC_ARM64_PRODUCTS_DIR:-$work/products}"

workflow_blob() {
  local sha=$1 path=.github/workflows/nightly.yml blob
  if blob="$(git -C "$repo_root" rev-parse -q --verify "$sha:$path" 2>/dev/null)"; then
    printf '%s\n' "$blob"
    return 0
  fi
  [[ -n "${GH_TOKEN:-}" && -n "${GITHUB_REPOSITORY:-}" ]] || return 1
  curl -fsS --retry 2 --connect-timeout 10 --max-time 30 -H @- \
    -H 'Accept: application/vnd.github+json' \
    "${GITHUB_API_URL:-https://api.github.com}/repos/$GITHUB_REPOSITORY/contents/$path?ref=$sha" \
    < <(printf '%s\n' "Authorization: Bearer $GH_TOKEN") 2>/dev/null \
    | python3 -I -c 'import json, re, sys; blob = str(json.load(sys.stdin).get("sha", "")); sys.exit(1) if not re.fullmatch("[0-9a-f]{40}", blob) else print(blob)'
}

workflow_matches() {
  local workflow_sha="${GITHUB_WORKFLOW_SHA:-}" head ours theirs
  [[ "$workflow_sha" =~ ^[0-9a-f]{40}$ ]] || return 1
  head="$(git -C "$repo_root" rev-parse HEAD 2>/dev/null)" || return 1
  ours="$(workflow_blob "$head")" || return 1
  [[ "$head" == "$workflow_sha" ]] && return 0
  theirs="$(workflow_blob "$workflow_sha")" || return 1
  [[ "$ours" == "$theirs" ]]
}

compute_key() {
  local recipe compile_track xcode sdk sdk_build
  xcode="$(xcodebuild -version)" || return 1
  sdk="$(xcrun --sdk macosx --show-sdk-version)" || return 1
  sdk_build="$(xcrun --sdk macosx --show-sdk-build-version)" || return 1
  [[ -n "$xcode" && -n "$sdk" && -n "$sdk_build" ]] || return 1
  recipe="$(python3 -I -c 'import sys; sys.path.insert(0, sys.argv[1]); import nightly_arm64_product_reuse as r; print(r.RECIPE)' "$repo_root/scripts/ci")"
  compile_track="$(python3 -I -c 'import sys; sys.path.insert(0, sys.argv[1]); import nightly_arm64_product_reuse as r; print(r.compile_track(sys.argv[2]))' "$repo_root/scripts/ci" "${NIGHTLY_PRODUCT_TRACK:-}")"
  python3 -I "$repo_root/scripts/ci/job_input_fingerprint.py" nightly-arm64-product --root "$repo_root" \
    --extra "xcode=$xcode" \
    --extra "sdk=$sdk $sdk_build" \
    --extra "arch=arm64" \
    --extra "recipe=$recipe" \
    --extra "compile_track=$compile_track" \
    --extra "compile_archs=arm64" \
    --extra "import_variant=${NIGHTLY_PRODUCT_IMPORT_VARIANT-}" \
    --extra "swift_import_flags=${NIGHTLY_PRODUCT_SWIFT_IMPORT_FLAGS-}" \
    --extra "empty_browser_sources=${NIGHTLY_PRODUCT_EMPTY_BROWSER_SOURCES-}" \
    --extra "password_readers_out=${NIGHTLY_PRODUCT_PASSWORD_READERS_OUT-}" \
    | sed -n 's/^fingerprint=//p'
}

# The compile step still has the actual flags and toolchain. Keep the key in
# the ordinary prebuild handoff even if the later index upload is skipped.
handoff_key() {
  local key head
  [[ "${GITHUB_EVENT_NAME:-}" == push && "${GITHUB_REF:-}" == refs/heads/nightly-next &&
     "${BUILD_TRACK:-}" == nightly-next && "${NIGHTLY_COMPILE_ARCHS:-}" == arm64 &&
     "${NIGHTLY_FAST_BUILD:-}" != true && "${CMUX_LIVE_CODE_BUILD:-0}" != 1 &&
     "${IMPORT_VARIANT:-}" == full && "${SWIFT_IMPORT_FLAGS-}" == "" &&
     "${EMPTY_BROWSER_SOURCES:-}" == false ]] || return 0
  workflow_matches || return 0
  head="$(git -C "$repo_root" rev-parse HEAD)" || return 0
  [[ "$head" == "${GITHUB_SHA:-}" ]] || return 0
  # Only normal RC-compatible builds (full import, no disabled readers).
  key="$(NIGHTLY_PRODUCT_TRACK=nightly-next NIGHTLY_PRODUCT_IMPORT_VARIANT=full \
    NIGHTLY_PRODUCT_SWIFT_IMPORT_FLAGS="" NIGHTLY_PRODUCT_EMPTY_BROWSER_SOURCES=false \
    NIGHTLY_PRODUCT_PASSWORD_READERS_OUT=false compute_key)" || return 0
  if [[ "$key" =~ ^[0-9a-f]{64}$ ]]; then
    echo "CMUX_ARM64_COMPILE_KEY=$head:$key" >> "$GITHUB_ENV"
  fi
}

lookup_once() {
  local key
  if ! workflow_matches; then
    echo "key="
    echo "hit=false"
    echo "products_dir="
    echo "reason=the running nightly.yml (${GITHUB_WORKFLOW_SHA:-unset}) is not the build commit's, or cannot be read"
    return 0
  fi
  key="$(compute_key)" || key=""
  echo "key=$key"
  python3 -I "$repo_root/scripts/ci/nightly_arm64_product_reuse.py" lookup --key "${key:-none}" \
    --source-sha "$(git -C "$repo_root" rev-parse HEAD)" --skip "${SKIP_REASON:-}" --out "$work/lookup" --products "$products" --timeout 240
}

lookup() {
  local result status=0
  rm -rf -- "$products"
  result="$(lookup_once)" || status=$?
  if (( status != 0 )) || ! grep -qx 'hit=true' < <(printf '%s\n' "$result"); then
    rm -rf -- "$products"
    grep -q '^hit=' < <(printf '%s\n' "$result") || result+=$'\nhit=false\nreason=the arm64 lookup failed (exit '"$status"')'
    grep -q '^products_dir=' < <(printf '%s\n' "$result") || result+=$'\nproducts_dir='
  fi
  printf '%s\n' "$result"
}

record() {
  local key manifest="$work/record/manifest.json"
  if [[ -n "${SKIP_REASON:-}" ]]; then
    echo "key="
    echo "manifest="
    echo "arm64 product record skipped: $SKIP_REASON" >&2
    return 0
  fi
  if ! workflow_matches; then
    echo "key="
    echo "manifest="
    echo "arm64 product record skipped: workflow nightly.yml does not match build commit" >&2
    return 0
  fi
  key="$(compute_key)" || key=""
  if [[ ! "$key" =~ ^[0-9a-f]{64}$ ]]; then
    echo "key="
    echo "manifest="
    echo "arm64 product record skipped: no fingerprint key" >&2
    return 0
  fi
  local extra_args=()
  if [[ -n "${PREBUILT_MANIFEST:-}" && -f "${PREBUILT_MANIFEST}" ]]; then
    extra_args+=(--prebuilt-manifest "$PREBUILT_MANIFEST")
  elif [[ -n "${ARCHIVE_PATH:-}" && -f "${ARCHIVE_PATH}" ]]; then
    extra_args+=(--archive "$ARCHIVE_PATH")
  else
    echo "key=$key"
    echo "manifest="
    echo "arm64 product record skipped: neither PREBUILT_MANIFEST nor ARCHIVE_PATH exists" >&2
    return 0
  fi
  [[ -z "${PRODUCT_ARTIFACT:-}" ]] || extra_args+=(--product-artifact "$PRODUCT_ARTIFACT")
  [[ -z "${PRODUCER_JOB:-}" ]] || extra_args+=(--producer-job "$PRODUCER_JOB")
  if ! python3 -I "$repo_root/scripts/ci/nightly_arm64_product_reuse.py" record \
      --key "$key" --sha "${BUILD_SHA:?}" --out "$manifest" "${extra_args[@]}" >&2; then
    echo "key=$key"
    echo "manifest="
    return 0
  fi
  echo "key=$key"
  echo "manifest=$manifest"
}

case "${1:-}" in
  handoff-key) handoff_key ;;
  lookup) lookup ;;
  record) record ;;
  *) echo "usage: nightly-arm64-product.sh lookup|record|handoff-key" >&2; exit 2 ;;
esac
