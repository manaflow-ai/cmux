#!/usr/bin/env bash
# Regression test: a checkout that was not created through cmuxterm-hq has no
# scripts/dev-backend.sh, so a tagged reload needs an explicit way to build
# against the local dev origin instead of exiting before the build starts.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/lib/dev-backend-origin.sh
source "$ROOT_DIR/scripts/lib/dev-backend-origin.sh"

CHECKOUT="$(mktemp -d)"
trap 'rm -rf "$CHECKOUT"' EXIT
mkdir -p "$CHECKOUT/scripts"
LOCAL_ORIGIN="http://localhost:4123"

fail() { echo "FAIL: $*" >&2; exit 1; }

# Default stays strict: no helper and no URL is an error, and the message
# names the opt-in so a contributor is not left at a dead end.
unset CMUX_DEV_BACKEND_URL CMUX_DEV_BACKEND_MODE CMUX_DEV_BACKEND_TAILSCALE_HOST
if out="$(cmux_resolve_tagged_backend probe "$CHECKOUT" "$LOCAL_ORIGIN" 2>&1)"; then
  fail "default mode resolved '$out' without the shared backend helper"
fi
[[ "$out" == *"CMUX_DEV_BACKEND_MODE=local"* ]] \
  || fail "the error does not tell a non-hq checkout how to proceed: $out"
echo "PASS: default mode still requires the shared backend and names the opt-in"

# Opt-in: local mode returns the local dev origin and needs no helper.
out="$(CMUX_DEV_BACKEND_MODE=local cmux_resolve_tagged_backend probe "$CHECKOUT" "$LOCAL_ORIGIN")" \
  || fail "local mode failed without the shared backend helper"
[[ "$out" == "$LOCAL_ORIGIN" ]] || fail "local mode resolved '$out', expected '$LOCAL_ORIGIN'"
echo "PASS: CMUX_DEV_BACKEND_MODE=local resolves the local dev origin"

# Local mode must not quietly accept a shared URL, and an unknown mode is an error.
if CMUX_DEV_BACKEND_MODE=local CMUX_DEV_BACKEND_URL="https://dev-backend.example.ts.net:3800/" \
    cmux_resolve_tagged_backend probe "$CHECKOUT" "$LOCAL_ORIGIN" >/dev/null 2>&1; then
  fail "local mode accepted CMUX_DEV_BACKEND_URL"
fi
if CMUX_DEV_BACKEND_MODE=bogus cmux_resolve_tagged_backend probe "$CHECKOUT" "$LOCAL_ORIGIN" >/dev/null 2>&1; then
  fail "an unknown CMUX_DEV_BACKEND_MODE was accepted"
fi
echo "PASS: local mode rejects a shared URL, and unknown modes are rejected"

# A helper cannot establish trust for its own hostname. Unregistered hosts
# require explicit configuration even when the helper is available.
cat > "$CHECKOUT/scripts/dev-backend.sh" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  start) exit 0 ;;
  url) printf '%s\n' 'https://helper-backend.example.ts.net:3800' ;;
  *) exit 2 ;;
esac
EOF
chmod +x "$CHECKOUT/scripts/dev-backend.sh"
if out="$(cmux_resolve_tagged_backend probe "$CHECKOUT" "$LOCAL_ORIGIN" 2>&1)"; then
  fail "helper URL established trust without CMUX_DEV_BACKEND_TAILSCALE_HOST: $out"
fi
[[ "$out" == *"CMUX_DEV_BACKEND_TAILSCALE_HOST"* ]] \
  || fail "missing trusted host error was unclear: $out"
echo "PASS: unregistered helper output is rejected without a trusted host"

# Exercise the URL-only hosted workflow with a synthetic host in place of the registered pin.
(
  sed 's/8873fcf4aa75a346334ac3892033ca0551272e422fff4a59561b54da461a05c2/4f16cf301ae2bbd9acebd1ec4441444d9f1bf7c7c2b8f91026e8ed96381a6dba/' \
    "$ROOT_DIR/scripts/lib/dev-backend-origin.sh" > "$CHECKOUT/hosted.sh"
  # shellcheck source=/dev/null
  source "$CHECKOUT/hosted.sh"
  export CMUX_DEV_BACKEND_URL=https://dev-backend.example.ts.net:3800
  out="$(cmux_resolve_tagged_backend probe "$CHECKOUT" "$LOCAL_ORIGIN")" || fail "registered host rejected"
  [[ "$out" == "$CMUX_DEV_BACKEND_URL/" ]] || fail "unexpected hosted origin: $out"
  if CMUX_DEV_BACKEND_TAILSCALE_HOST=other.example.ts.net \
      cmux_resolve_tagged_backend probe "$CHECKOUT" "$LOCAL_ORIGIN" >/dev/null 2>&1; then
    fail "the default pin overrode an explicitly configured host"
  fi
)
echo "PASS: URL-only hosted builds require the registered host and respect explicit configuration"

# The shared path is unchanged: a valid tailnet URL still resolves.
out="$(CMUX_DEV_BACKEND_TAILSCALE_HOST=dev-backend.example.ts.net CMUX_DEV_BACKEND_URL="https://dev-backend.example.ts.net:3800" \
  cmux_resolve_tagged_backend probe "$CHECKOUT" "$LOCAL_ORIGIN")" || fail "shared URL no longer resolves"
[[ "$out" == "https://dev-backend.example.ts.net:3800/" ]] || fail "shared URL resolved to '$out'"
echo "PASS: the shared backend path is unchanged"

# The caller contract in reload.sh. The resolver tests above would still pass if
# reload.sh stopped handing over its local origin, or baked a shared backend URL
# into a local-mode app, so pin both.
RELOAD="$ROOT_DIR/scripts/reload.sh"
grep -Fq 'cmux_resolve_tagged_backend "$TAG_SLUG" "$PWD" "$CMUX_DEV_ORIGIN"' "$RELOAD" \
  || fail "reload.sh must pass its local dev origin to cmux_resolve_tagged_backend"
awk '
  /if \[\[ "\$\{CMUX_DEV_BACKEND_MODE:-remote\}" != "local" \]\]; then/ { guarded = 1; next }
  guarded && /export CMUX_DEV_BACKEND_URL="\$CMUX_DEV_ORIGIN"/ { found = 1 }
  guarded && /^  fi$/ { guarded = 0 }
  !guarded && /export CMUX_DEV_BACKEND_URL=/ { unguarded = 1 }
  END { exit (found && !unguarded) ? 0 : 1 }
' "$RELOAD" || fail "reload.sh must export CMUX_DEV_BACKEND_URL only outside local mode"
echo "PASS: reload.sh passes its local origin and never exports a backend URL in local mode"
