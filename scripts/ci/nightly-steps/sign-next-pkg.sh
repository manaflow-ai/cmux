#!/usr/bin/env bash
# Sign, notarize and publish an unsigned nightly-next installer package.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
SECURITY="${SECURITY:-security}"
PRODUCTSIGN="${PRODUCTSIGN:-productsign}"
KEYCHAIN_TOOL="${KEYCHAIN_TOOL:-$ROOT/scripts/ci/signing-keychain.sh}"
XCRUN="${XCRUN:-xcrun}"
UPLOAD="${UPLOAD:-python3 $ROOT/scripts/ci/upload-r2-object.py}"
GUARD="${GUARD:-python3 $ROOT/scripts/ci/nightly-next-guard.py}"

say() { echo "next-pkg: $*"; [ -n "${GITHUB_STEP_SUMMARY:-}" ] && echo "next-pkg: $*" >>"$GITHUB_STEP_SUMMARY"; return 0; }

main() {
  local pkg="${1:-}" out_dir="${2:-}"
  [ -f "$pkg" ] && [ -n "$out_dir" ] || { say "usage: sign-next-pkg.sh PKG OUT_DIR; no package"; return 0; }
  mkdir -p "$out_dir" || { say "cannot make $out_dir; no package"; return 0; }
  local work; work="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/sign-next-pkg.XXXXXX")"
  trap 'rm -rf "$work"' RETURN
  "$KEYCHAIN_TOOL" unlock >/dev/null 2>&1 || { say "the signing keychain could not be unlocked; no package"; return 0; }
  local identity
  identity="$("$SECURITY" find-identity -v -p basic build.keychain 2>/dev/null | sed -n 's/.*"\(Developer ID Installer: [^"]*\)".*/\1/p' | head -1)"
  [ -n "$identity" ] || { say "the signing certificate holds no Developer ID Installer identity; no package"; return 0; }
  local stem; stem="$(basename "$pkg" .pkg)"
  local signed="$work/$stem.signed.pkg"
  if ! "$PRODUCTSIGN" --sign "$identity" --keychain build.keychain "$pkg" "$signed"; then
    say "productsign failed; no package"; return 0
  fi
  local notary="$work/notary" result
  mkdir -p "$notary"
  source "$ROOT/scripts/ci/lib/notary-auth.sh"
  notary_auth_init "$notary" || { say "no notarization credentials; no package"; return 0; }
  if ! result="$("$XCRUN" notarytool submit "$signed" "${NOTARY_AUTH_ARGS[@]}" --wait --timeout "${CMUX_PKG_NOTARY_TIMEOUT:-40m}" 2>&1)"; then
    say "notarytool failed: $result"; return 0
  fi
  echo "$result"
  printf '%s\n' "$result" | grep -qE '^ *status: Accepted' || { say "Apple did not accept $signed"; return 0; }
  "$XCRUN" stapler staple "$signed" >/dev/null 2>&1 || { say "stapling failed; no package"; return 0; }
  local out="$out_dir/$stem.pkg" key stable="" uploaded=""
  mv "$signed" "$out"
  [ -n "${CHANNEL_DMG_PREFIX:-}" ] && [ -n "${NIGHTLY_VARIANT:-}" ] && stable="${CHANNEL_DMG_PREFIX}-${NIGHTLY_VARIANT}.pkg"
  if [ -z "${R2_ENDPOINT:-}" ] || [ -z "${NIGHTLY_NEXT_R2_BUCKET:-}" ]; then
    say "built $out; no R2 credentials, not uploaded"; return 0
  fi
  for key in "$stem.pkg" ${stable:+"$stable"}; do
    local cache="public, max-age=31536000, immutable"
    [ "$key" = "$stable" ] && cache="no-cache, no-store, must-revalidate"
    if ! $GUARD r2-key "$NIGHTLY_NEXT_R2_BUCKET" "${NIGHTLY_NEXT_R2_PREFIX:-}$key" >/dev/null; then
      say "nightly-next-guard refused ${NIGHTLY_NEXT_R2_PREFIX:-}$key"; continue
    fi
    if $UPLOAD --file "$out" --endpoint-url "$R2_ENDPOINT" --bucket "$NIGHTLY_NEXT_R2_BUCKET" --key "${NIGHTLY_NEXT_R2_PREFIX:-}$key" --content-type application/octet-stream --cache-control "$cache" >/dev/null; then
      uploaded="$uploaded ${NIGHTLY_NEXT_R2_PREFIX:-}$key"
    else
      say "upload of ${NIGHTLY_NEXT_R2_PREFIX:-}$key failed"
    fi
  done
  say "built $(basename "$out") (signed by $identity, notarized, stapled); uploaded:${uploaded:- nothing}"
  [ -n "$stable" ] && [ "$uploaded" = " ${NIGHTLY_NEXT_R2_PREFIX:-}$stem.pkg ${NIGHTLY_NEXT_R2_PREFIX:-}$stable" ] && [ -n "${GITHUB_OUTPUT:-}" ] && echo "uploaded=true" >>"$GITHUB_OUTPUT"
}

main "$@"
exit 0