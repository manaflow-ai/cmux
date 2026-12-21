#!/usr/bin/env bash
set -euo pipefail

# Launch a tagged Debug cmux macOS app pointed at a Cloud v3 local dev bridge
# (or cohort-routed Cloud VM API) side-by-side with stable cmux, without
# mutating ~/.cmux-dev.env or affecting Release users.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

CMUX_TAG="${CMUX_TAG:-cloudv3}"
CMUX_VM_API_BASE_URL="${CMUX_VM_API_BASE_URL:-http://127.0.0.1:7338}"
CMUX_CLOUD_BACKEND="${CMUX_CLOUD_BACKEND:-v3}"
APP_PATH="${CMUX_CLOUD_V3_APP_PATH:-}"
BUILD_FIRST=0
DRY_RUN=0
WRITE_TAG_PROFILE=0

usage() {
  cat <<'EOF'
Usage: ./scripts/dev-cloud-v3.sh [options]

Launch a tagged Debug cmux macOS app configured for Cloud v3 development
side-by-side with stable cmux, without modifying ~/.cmux-dev.env.

Defaults:
  CMUX_TAG=cloudv3
  CMUX_VM_API_BASE_URL=http://127.0.0.1:7338
  CMUX_CLOUD_BACKEND=v3

Options:
  --tag <name>              Tagged Debug app slug (default: cloudv3)
  --vm-api-base-url <url>   Cloud VM API / local bridge URL (default: http://127.0.0.1:7338)
  --backend <v3|v1>         Debug X-Cmux-Cloud-Backend header value (default: v3)
  --app <path>              Path to an existing tagged Debug .app bundle
  --build                   Build/refresh the tagged Debug app via scripts/reload.sh first
  --write-tag-profile       Write ~/.config/cmux/dev-profiles/<tag>.env (never touches ~/.cmux-dev.env)
                            so Dock/Finder relaunches keep this tag's Cloud v3 overrides
  --dry-run                 Print the resolved settings and launch command without executing
  -h, --help                Show this help

Examples:
  # 1. Start the Cloud v3 local GUI bridge (in cmux-platform):
  #      bun experiments/cloud-v3-gui-bridge/dev-vm-api-bridge.ts --port 7338
  #
  # 2. Build and launch a tagged Debug cmux app against it:
  ./scripts/dev-cloud-v3.sh --build

  # Launch an already-built tagged Debug app against a custom cohort router URL:
  CMUX_VM_API_BASE_URL=http://127.0.0.1:7338 ./scripts/dev-cloud-v3.sh --app "/path/to/cmux DEV cloudv3.app"

  # Temporarily test classic v1 through the same cohort router:
  ./scripts/dev-cloud-v3.sh --backend v1 --app "/path/to/cmux DEV cloudv3.app"
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --tag)
      CMUX_TAG="${2:-}"
      [[ -n "$CMUX_TAG" ]] || { echo "error: --tag requires a value" >&2; exit 1; }
      shift 2
      ;;
    --vm-api-base-url)
      CMUX_VM_API_BASE_URL="${2:-}"
      [[ -n "$CMUX_VM_API_BASE_URL" ]] || { echo "error: --vm-api-base-url requires a value" >&2; exit 1; }
      shift 2
      ;;
    --backend)
      CMUX_CLOUD_BACKEND="${2:-}"
      [[ -n "$CMUX_CLOUD_BACKEND" ]] || { echo "error: --backend requires v3 or v1" >&2; exit 1; }
      shift 2
      ;;
    --app)
      APP_PATH="${2:-}"
      [[ -n "$APP_PATH" ]] || { echo "error: --app requires a path" >&2; exit 1; }
      shift 2
      ;;
    --build)
      BUILD_FIRST=1
      shift
      ;;
    --write-tag-profile)
      WRITE_TAG_PROFILE=1
      shift
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "error: unknown argument: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

if [[ ! "$CMUX_TAG" =~ ^[A-Za-z0-9._-]+$ ]]; then
  echo "error: invalid CMUX_TAG '$CMUX_TAG' (allowed: letters, digits, ., _, -)" >&2
  exit 1
fi

CMUX_CLOUD_BACKEND="$(printf '%s' "$CMUX_CLOUD_BACKEND" | tr '[:upper:]' '[:lower:]')"
case "$CMUX_CLOUD_BACKEND" in
  v1|v3) ;;
  *)
    echo "error: CMUX_CLOUD_BACKEND must be 'v3' or 'v1' (got '$CMUX_CLOUD_BACKEND')" >&2
    exit 1
    ;;
esac

if [[ ! "$CMUX_VM_API_BASE_URL" =~ ^https?://[^[:space:]]+$ ]]; then
  echo "error: CMUX_VM_API_BASE_URL must be an http:// or https:// URL (got '$CMUX_VM_API_BASE_URL')" >&2
  exit 1
fi

sanitize_tag_slug() {
  printf '%s' "$1" \
    | tr '[:upper:]' '[:lower:]' \
    | sed -E 's/[^a-z0-9]+/-/g; s/^-+//; s/-+$//; s/-+/-/g'
}

TAG_SLUG="$(sanitize_tag_slug "$CMUX_TAG")"
if [[ -z "$TAG_SLUG" ]]; then
  echo "error: CMUX_TAG '$CMUX_TAG' produced an empty slug" >&2
  exit 1
fi

find_tagged_debug_app() {
  local derived_root="${CMUX_DERIVED_DATA:-/tmp/cmux-dev-${TAG_SLUG}}"
  local direct_paths=(
    "${derived_root}/Build/Products/Debug/cmux DEV ${TAG_SLUG}.app"
    "${derived_root}/Build/Products/Debug/cmux DEV.app"
  )
  local path
  for path in "${direct_paths[@]}"; do
    if [[ -d "$path" ]]; then
      printf '%s\n' "$path"
      return 0
    fi
  done
  local old_nullglob
  old_nullglob="$(shopt -p nullglob || true)"
  shopt -s nullglob
  local matches=("${HOME}/Library/Developer/Xcode/DerivedData"/cmux-*/Build/Products/Debug/"cmux DEV ${TAG_SLUG}.app")
  eval "$old_nullglob"
  if [[ "${#matches[@]}" -gt 0 && -d "${matches[0]}" ]]; then
    printf '%s\n' "${matches[0]}"
    return 0
  fi
  return 1
}

verify_is_not_release_bundle() {
  local bundle_path="$1"
  local plist="$bundle_path/Contents/Info.plist"
  if [[ -f "$plist" ]] && command -v /usr/libexec/PlistBuddy >/dev/null 2>&1; then
    local bundle_id
    bundle_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$plist" 2>/dev/null || true)"
    if [[ "$bundle_id" == "com.cmuxterm.app" ]]; then
      echo "error: refusing to launch stable Release bundle ($bundle_path, bundle id: $bundle_id)." >&2
      echo "       Use a tagged Debug build (./scripts/dev-cloud-v3.sh --build) so stable cmux stays untouched." >&2
      exit 1
    fi
  fi
}

if [[ "$BUILD_FIRST" -eq 1 ]]; then
  if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "[dry-run] \"$REPO_ROOT/scripts/reload.sh\" --tag \"$TAG_SLUG\" --build-only"
  else
    "$REPO_ROOT/scripts/reload.sh" --tag "$TAG_SLUG" --build-only
  fi
fi

if [[ -z "$APP_PATH" ]]; then
  APP_PATH="$(find_tagged_debug_app || true)"
fi

if [[ -z "$APP_PATH" ]]; then
  if [[ "$DRY_RUN" -eq 1 ]]; then
    APP_PATH="/tmp/cmux-dev-${TAG_SLUG}/Build/Products/Debug/cmux DEV ${TAG_SLUG}.app"
  else
    echo "error: could not locate a tagged Debug cmux app for tag '${TAG_SLUG}'." >&2
    echo "       Run './scripts/dev-cloud-v3.sh --build' or pass '--app /path/to/cmux DEV ${TAG_SLUG}.app'." >&2
    exit 1
  fi
fi

if [[ "$DRY_RUN" -eq 0 ]]; then
  if [[ ! -d "$APP_PATH" ]]; then
    echo "error: app bundle not found: $APP_PATH" >&2
    exit 1
  fi
  verify_is_not_release_bundle "$APP_PATH"
fi

GLOBAL_DEV_ENV="${HOME}/.cmux-dev.env"
TAG_PROFILE_DIR="${HOME}/.config/cmux/dev-profiles"
TAG_PROFILE_FILE="${TAG_PROFILE_DIR}/${TAG_SLUG}.env"

if [[ "$WRITE_TAG_PROFILE" -eq 1 ]]; then
  if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "[dry-run] write tag profile: $TAG_PROFILE_FILE (leaving $GLOBAL_DEV_ENV untouched)"
  else
    mkdir -p "$TAG_PROFILE_DIR"
    cat >"$TAG_PROFILE_FILE" <<EOF
# Managed by scripts/dev-cloud-v3.sh for tagged Debug app '${TAG_SLUG}'.
# Scoped exclusively to CMUX_TAG=${TAG_SLUG}; ~/.cmux-dev.env is untouched.
CMUX_VM_API_BASE_URL=${CMUX_VM_API_BASE_URL}
CMUX_CLOUD_BACKEND=${CMUX_CLOUD_BACKEND}
EOF
    echo "Wrote tag-scoped dev profile: $TAG_PROFILE_FILE"
  fi
elif [[ -f "$GLOBAL_DEV_ENV" ]] && grep -Eq '^[[:space:]]*(CMUX_VM_API_BASE_URL|CMUX_CLOUD_BACKEND)[[:space:]]*=' "$GLOBAL_DEV_ENV"; then
  echo "note: $GLOBAL_DEV_ENV defines CMUX_VM_API_BASE_URL or CMUX_CLOUD_BACKEND." >&2
  echo "      AuthEnvironment gives ~/.cmux-dev.env precedence over process env unless a tag profile exists." >&2
  echo "      Pass --write-tag-profile to scope overrides to $TAG_PROFILE_FILE without editing ~/.cmux-dev.env." >&2
fi

echo "Cloud v3 Debug launcher configuration:"
echo "  CMUX_TAG=${TAG_SLUG}"
echo "  CMUX_VM_API_BASE_URL=${CMUX_VM_API_BASE_URL}"
echo "  CMUX_CLOUD_BACKEND=${CMUX_CLOUD_BACKEND}"
echo "  APP_PATH=${APP_PATH}"
echo "  ~/.cmux-dev.env: untouched"

LAUNCH_CMD=(
  /usr/bin/open
  -n
  --env "CMUX_TAG=${TAG_SLUG}"
  --env "CMUX_VM_API_BASE_URL=${CMUX_VM_API_BASE_URL}"
  --env "CMUX_CLOUD_BACKEND=${CMUX_CLOUD_BACKEND}"
  "$APP_PATH"
)

if [[ "$DRY_RUN" -eq 1 ]]; then
  printf '[dry-run] %q' "${LAUNCH_CMD[0]}"
  for arg in "${LAUNCH_CMD[@]:1}"; do
    printf ' %q' "$arg"
  done
  printf '\n'
  exit 0
fi

exec "${LAUNCH_CMD[@]}"
