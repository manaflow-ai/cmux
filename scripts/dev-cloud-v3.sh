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
  --build                   Build and publish the tagged Debug app via scripts/reload.sh first
  --write-tag-profile       Upsert CMUX_VM_API_BASE_URL and CMUX_CLOUD_BACKEND in
                            ~/.config/cmux/dev-profiles/<tag>.env (preserving all other keys
                            and never touching ~/.cmux-dev.env)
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

  # Temporarily test classic v1 through the same cohort router (updating the tag profile if present):
  ./scripts/dev-cloud-v3.sh --backend v1 --write-tag-profile --app "/path/to/cmux DEV cloudv3.app"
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

read_env_file_value() {
  local file_path="$1"
  local target_key="$2"
  [[ -f "$file_path" ]] || return 1
  awk -v key="$target_key" '
    {
      line = $0
      sub(/^[[:space:]]+/, "", line)
      if (line == "" || substr(line, 1, 1) == "#") next
      eq = index(line, "=")
      if (eq == 0) next
      k = substr(line, 1, eq - 1)
      sub(/[[:space:]]+$/, "", k)
      if (k != key) next
      v = substr(line, eq + 1)
      sub(/^[[:space:]]+/, "", v)
      sub(/[[:space:]]+$/, "", v)
      if ((substr(v, 1, 1) == "\"" && substr(v, length(v), 1) == "\"") ||
          (substr(v, 1, 1) == "\x27" && substr(v, length(v), 1) == "\x27")) {
        v = substr(v, 2, length(v) - 2)
      }
      if (v != "") {
        print v
        found = 1
        exit 0
      }
      exit 1
    }
    END { if (!found) exit 1 }
  ' "$file_path"
}

upsert_tag_profile() {
  local file_path="$1"
  local url_val="$2"
  local backend_val="$3"
  local tmp_file
  mkdir -p "$(dirname "$file_path")"
  tmp_file="$(mktemp "${file_path}.tmp.XXXXXX")"
  if [[ -f "$file_path" ]]; then
    awk '
      {
        line = $0
        sub(/^[[:space:]]+/, "", line)
        if (line ~ /^CMUX_VM_API_BASE_URL[[:space:]]*=/ || line ~ /^CMUX_CLOUD_BACKEND[[:space:]]*=/) next
        print $0
      }
    ' "$file_path" >"$tmp_file"
  else
    cat >"$tmp_file" <<EOF
# Managed by scripts/dev-cloud-v3.sh for tagged Debug app '${TAG_SLUG}'.
# Scoped exclusively to CMUX_TAG=${TAG_SLUG}; ~/.cmux-dev.env is untouched.
EOF
  fi
  printf 'CMUX_VM_API_BASE_URL=%s\n' "$url_val" >>"$tmp_file"
  printf 'CMUX_CLOUD_BACKEND=%s\n' "$backend_val" >>"$tmp_file"
  mv "$tmp_file" "$file_path"
}

find_tagged_debug_app() {
  local derived_root="${CMUX_DERIVED_DATA:-/tmp/cmux-dev-${TAG_SLUG}}"
  local direct_path="${derived_root}/Build/Products/Debug/cmux DEV ${TAG_SLUG}.app"
  if [[ -d "$direct_path" ]]; then
    printf '%s\n' "$direct_path"
    return 0
  fi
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

check_profile_conflicts() {
  local tag_profile="$1"
  local global_env="$2"
  local key requested actual source_file
  for key in CMUX_VM_API_BASE_URL CMUX_CLOUD_BACKEND; do
    if [[ "$key" == "CMUX_VM_API_BASE_URL" ]]; then
      requested="$CMUX_VM_API_BASE_URL"
    else
      requested="$CMUX_CLOUD_BACKEND"
    fi

    actual=""
    source_file=""
    if actual="$(read_env_file_value "$tag_profile" "$key" 2>/dev/null)"; then
      source_file="$tag_profile"
    elif actual="$(read_env_file_value "$global_env" "$key" 2>/dev/null)"; then
      source_file="$global_env"
    fi

    if [[ -n "$source_file" ]]; then
      local actual_cmp="$actual"
      local requested_cmp="$requested"
      if [[ "$key" == "CMUX_CLOUD_BACKEND" ]]; then
        actual_cmp="$(printf '%s' "$actual" | tr '[:upper:]' '[:lower:]')"
        requested_cmp="$(printf '%s' "$requested" | tr '[:upper:]' '[:lower:]')"
      fi
      if [[ "$actual_cmp" != "$requested_cmp" ]]; then
        echo "error: $source_file sets $key=$actual, which overrides process env ($requested) in AuthEnvironment." >&2
        echo "       Pass --write-tag-profile to upsert $tag_profile (preserving unrelated entries and leaving ~/.cmux-dev.env untouched)." >&2
        exit 1
      fi
    fi
  done
}

check_production_auth_url_compatibility() {
  local tag_profile="$1"
  local global_env="$2"
  local bundle_path="${3:-}"
  local auth_env=""
  if auth_env="$(read_env_file_value "$tag_profile" CMUX_AUTH_ENVIRONMENT 2>/dev/null)"; then
    :
  elif auth_env="$(read_env_file_value "$global_env" CMUX_AUTH_ENVIRONMENT 2>/dev/null)"; then
    :
  elif [[ -n "${CMUX_AUTH_ENVIRONMENT:-}" ]]; then
    auth_env="${CMUX_AUTH_ENVIRONMENT}"
  elif [[ -n "$bundle_path" && -f "$bundle_path/Contents/Info.plist" ]] && command -v /usr/libexec/PlistBuddy >/dev/null 2>&1; then
    auth_env="$(/usr/libexec/PlistBuddy -c 'Print :LSEnvironment:CMUX_AUTH_ENVIRONMENT' "$bundle_path/Contents/Info.plist" 2>/dev/null || true)"
  fi
  auth_env="$(printf '%s' "$auth_env" | tr '[:upper:]' '[:lower:]' | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')"
  if [[ "$auth_env" == "production" ]]; then
    local normalized_url="${CMUX_VM_API_BASE_URL%/}"
    if [[ "$normalized_url" != "https://cmux.com" ]]; then
      echo "error: CMUX_AUTH_ENVIRONMENT=production pins AuthEnvironment.vmAPIBaseURL to https://cmux.com and ignores '$CMUX_VM_API_BASE_URL'." >&2
      echo "       Use development auth for a local Cloud v3 bridge, or pass --vm-api-base-url https://cmux.com for production auth." >&2
      exit 1
    fi
  fi
}

GLOBAL_DEV_ENV="${HOME}/.cmux-dev.env"
TAG_PROFILE_DIR="${HOME}/.config/cmux/dev-profiles"
TAG_PROFILE_FILE="${TAG_PROFILE_DIR}/${TAG_SLUG}.env"

check_production_auth_url_compatibility "$TAG_PROFILE_FILE" "$GLOBAL_DEV_ENV"

if [[ "$WRITE_TAG_PROFILE" -eq 1 ]]; then
  if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "[dry-run] upsert tag profile: $TAG_PROFILE_FILE (preserving unrelated entries; $GLOBAL_DEV_ENV untouched)"
  else
    upsert_tag_profile "$TAG_PROFILE_FILE" "$CMUX_VM_API_BASE_URL" "$CMUX_CLOUD_BACKEND"
    echo "Updated tag-scoped dev profile: $TAG_PROFILE_FILE (other entries preserved)"
  fi
else
  check_profile_conflicts "$TAG_PROFILE_FILE" "$GLOBAL_DEV_ENV"
fi

if [[ "$BUILD_FIRST" -eq 1 ]]; then
  if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "[dry-run] \"$REPO_ROOT/scripts/reload.sh\" --tag \"$TAG_SLUG\" --no-global-cli-links"
  else
    "$REPO_ROOT/scripts/reload.sh" --tag "$TAG_SLUG" --no-global-cli-links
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
  check_production_auth_url_compatibility "$TAG_PROFILE_FILE" "$GLOBAL_DEV_ENV" "$APP_PATH"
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
