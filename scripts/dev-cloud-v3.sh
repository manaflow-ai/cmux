#!/usr/bin/env bash
set -euo pipefail

# Launch a tagged Debug cmux macOS app with VMClient pointed at a Cloud v3
# local dev bridge (or cohort-routed Cloud VM API) side-by-side with stable cmux,
# without mutating ~/.cmux-dev.env, redirecting non-VM Cloud clients, or
# affecting Release users.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

CMUX_TAG="${CMUX_TAG:-cloudv3}"
CMUX_CLOUD_VM_BRIDGE_BASE_URL="${CMUX_CLOUD_VM_BRIDGE_BASE_URL:-${CMUX_VM_API_BASE_URL:-http://127.0.0.1:7338}}"
CMUX_CLOUD_BACKEND="${CMUX_CLOUD_BACKEND:-v3}"
APP_PATH="${CMUX_CLOUD_V3_APP_PATH:-}"
BUILD_FIRST=0
DRY_RUN=0
WRITE_TAG_PROFILE=0

usage() {
  cat <<'EOF'
Usage: ./scripts/dev-cloud-v3.sh [options]

Launch a tagged Debug cmux macOS app configured for Cloud v3 VM development
side-by-side with stable cmux, without modifying ~/.cmux-dev.env or redirecting
non-VM Cloud clients (Teams, AI accounts, Coderouter, Remotes).

Defaults:
  CMUX_TAG=cloudv3
  CMUX_CLOUD_VM_BRIDGE_BASE_URL=http://127.0.0.1:7338
  CMUX_CLOUD_BACKEND=v3

Options:
  --tag <name>              Tagged Debug app slug (default: cloudv3)
  --bridge-url <url>        VMClient-only bridge / cohort router URL (default: http://127.0.0.1:7338)
  --vm-api-base-url <url>   Alias for --bridge-url
  --backend <v3|v1>         Debug X-Cmux-Cloud-Backend header value (default: v3)
  --app <path>              Path to an existing tagged Debug .app bundle
  --build                   Build and publish the tagged Debug app via scripts/reload.sh first
  --write-tag-profile       Upsert CMUX_CLOUD_VM_BRIDGE_BASE_URL and CMUX_CLOUD_BACKEND in
                            ~/.config/cmux/dev-profiles/<tag>.env after verifying the target bundle
                            (preserving all other keys and never touching ~/.cmux-dev.env)
  --dry-run                 Print the resolved settings and launch command without executing
  -h, --help                Show this help

Examples:
  # 1. Start the Cloud v3 local GUI bridge (in cmux-platform):
  #      bun experiments/cloud-v3-gui-bridge/dev-vm-api-bridge.ts --port 7338
  #
  # 2. Build and launch a tagged Debug cmux app against it:
  ./scripts/dev-cloud-v3.sh --build

  # Launch an already-built tagged Debug app against a custom cohort router URL:
  CMUX_CLOUD_VM_BRIDGE_BASE_URL=http://127.0.0.1:7338 ./scripts/dev-cloud-v3.sh --app "/path/to/cmux DEV cloudv3.app"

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
    --bridge-url|--vm-api-base-url)
      CMUX_CLOUD_VM_BRIDGE_BASE_URL="${2:-}"
      [[ -n "$CMUX_CLOUD_VM_BRIDGE_BASE_URL" ]] || { echo "error: $1 requires a value" >&2; exit 1; }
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

if [[ "$BUILD_FIRST" -eq 1 && -n "$APP_PATH" ]]; then
  echo "error: --build and --app cannot be used together (either build the tagged app or launch an existing bundle)." >&2
  exit 1
fi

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

if [[ ! "$CMUX_CLOUD_VM_BRIDGE_BASE_URL" =~ ^https?://[^[:space:]]+$ ]]; then
  echo "error: CMUX_CLOUD_VM_BRIDGE_BASE_URL must be an http:// or https:// URL (got '$CMUX_CLOUD_VM_BRIDGE_BASE_URL')" >&2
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
      sub(/\r$/, "", line)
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
      if (length(v) >= 2 &&
          ((substr(v, 1, 1) == "\"" && substr(v, length(v), 1) == "\"") ||
           (substr(v, 1, 1) == "\x27" && substr(v, length(v), 1) == "\x27"))) {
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
    if ! awk '
      {
        line = $0
        sub(/\r$/, "", line)
        sub(/^[[:space:]]+/, "", line)
        if (line ~ /^CMUX_CLOUD_VM_BRIDGE_BASE_URL[[:space:]]*=/ || line ~ /^CMUX_CLOUD_BACKEND[[:space:]]*=/) next
        print $0
      }
    ' "$file_path" >"$tmp_file"; then
      rm -f "$tmp_file"
      return 1
    fi
  else
    cat >"$tmp_file" <<EOF
# Managed by scripts/dev-cloud-v3.sh for tagged Debug app '${TAG_SLUG}'.
# Scoped exclusively to CMUX_TAG=${TAG_SLUG} and VMClient; ~/.cmux-dev.env is untouched.
EOF
  fi
  printf 'CMUX_CLOUD_VM_BRIDGE_BASE_URL=%s\n' "$url_val" >>"$tmp_file"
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

verify_is_debug_bundle() {
  local bundle_path="$1"
  local plist="$bundle_path/Contents/Info.plist"
  if [[ -f "$plist" ]] && command -v /usr/libexec/PlistBuddy >/dev/null 2>&1; then
    local bundle_id
    bundle_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$plist" 2>/dev/null || true)"
    case "$bundle_id" in
      com.cmuxterm.app|com.cmuxterm.app.nightly|com.cmuxterm.app.rc)
        echo "error: refusing to launch non-Debug channel bundle ($bundle_path, bundle id: $bundle_id)." >&2
        echo "       Use a tagged Debug build (./scripts/dev-cloud-v3.sh --build) so shipping cmux stays untouched." >&2
        exit 1
        ;;
    esac
  fi
}

verify_bundle_tag_matches() {
  local bundle_path="$1"
  local expected_slug="$2"
  local plist="$bundle_path/Contents/Info.plist"
  if [[ -f "$plist" ]] && command -v /usr/libexec/PlistBuddy >/dev/null 2>&1; then
    local baked_tag baked_slug
    baked_tag="$(/usr/libexec/PlistBuddy -c 'Print :LSEnvironment:CMUX_TAG' "$plist" 2>/dev/null || true)"
    baked_tag="$(printf '%s' "$baked_tag" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')"
    if [[ -n "$baked_tag" ]]; then
      baked_slug="$(sanitize_tag_slug "$baked_tag")"
      if [[ "$baked_slug" != "$expected_slug" ]]; then
        echo "error: bundle '$bundle_path' is baked for CMUX_TAG='$baked_tag' (slug '$baked_slug'), which does not match --tag '$expected_slug'." >&2
        echo "       Pass --tag '$baked_slug' or select the matching tagged Debug app bundle." >&2
        exit 1
      fi
    fi
  fi
}

check_profile_conflicts() {
  local tag_profile="$1"
  local global_env="$2"
  local key requested actual source_file
  for key in CMUX_CLOUD_VM_BRIDGE_BASE_URL CMUX_CLOUD_BACKEND; do
    if [[ "$key" == "CMUX_CLOUD_VM_BRIDGE_BASE_URL" ]]; then
      requested="$CMUX_CLOUD_VM_BRIDGE_BASE_URL"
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
  elif [[ -n "$bundle_path" && -f "$bundle_path/Contents/Info.plist" ]] && command -v /usr/libexec/PlistBuddy >/dev/null 2>&1; then
    auth_env="$(/usr/libexec/PlistBuddy -c 'Print :LSEnvironment:CMUX_AUTH_ENVIRONMENT' "$bundle_path/Contents/Info.plist" 2>/dev/null || true)"
  fi
  auth_env="$(printf '%s' "$auth_env" | tr '[:upper:]' '[:lower:]' | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')"
  if [[ "$auth_env" == "production" ]]; then
    local normalized_url
    normalized_url="$(printf '%s' "${CMUX_CLOUD_VM_BRIDGE_BASE_URL%/}" | tr '[:upper:]' '[:lower:]')"
    if [[ "$normalized_url" != "https://cmux.com" ]]; then
      echo "error: CMUX_AUTH_ENVIRONMENT=production pins AuthEnvironment.cloudVMClientBaseURL to https://cmux.com and ignores '$CMUX_CLOUD_VM_BRIDGE_BASE_URL'." >&2
      echo "       Use development auth for a local Cloud v3 bridge, or pass --bridge-url https://cmux.com for production auth." >&2
      exit 1
    fi
  fi
}

GLOBAL_DEV_ENV="${HOME}/.cmux-dev.env"
TAG_PROFILE_DIR="${HOME}/.config/cmux/dev-profiles"
TAG_PROFILE_FILE="${TAG_PROFILE_DIR}/${TAG_SLUG}.env"

# Pre-build fast checks before running reload.sh or mutating tag profiles.
check_production_auth_url_compatibility "$TAG_PROFILE_FILE" "$GLOBAL_DEV_ENV"
if [[ "$WRITE_TAG_PROFILE" -eq 0 ]]; then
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

# Verify one target bundle identity & auth compatibility before persisting tag profile or launching.
if [[ "$DRY_RUN" -eq 0 ]]; then
  if [[ ! -d "$APP_PATH" ]]; then
    echo "error: app bundle not found: $APP_PATH" >&2
    exit 1
  fi
  verify_is_debug_bundle "$APP_PATH"
  verify_bundle_tag_matches "$APP_PATH" "$TAG_SLUG"
  check_production_auth_url_compatibility "$TAG_PROFILE_FILE" "$GLOBAL_DEV_ENV" "$APP_PATH"
fi

if [[ "$WRITE_TAG_PROFILE" -eq 1 ]]; then
  if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "[dry-run] upsert tag profile: $TAG_PROFILE_FILE (preserving unrelated entries; $GLOBAL_DEV_ENV untouched)"
  else
    upsert_tag_profile "$TAG_PROFILE_FILE" "$CMUX_CLOUD_VM_BRIDGE_BASE_URL" "$CMUX_CLOUD_BACKEND"
    echo "Updated tag-scoped dev profile: $TAG_PROFILE_FILE (other entries preserved)"
  fi
fi

echo "Cloud v3 Debug launcher configuration:"
echo "  CMUX_TAG=${TAG_SLUG}"
echo "  CMUX_CLOUD_VM_BRIDGE_BASE_URL=${CMUX_CLOUD_VM_BRIDGE_BASE_URL} (VMClient only; non-VM clients keep default backend)"
echo "  CMUX_CLOUD_BACKEND=${CMUX_CLOUD_BACKEND}"
echo "  APP_PATH=${APP_PATH}"
echo "  ~/.cmux-dev.env: untouched"

LAUNCH_CMD=(
  /usr/bin/open
  -n
  --env "CMUX_TAG=${TAG_SLUG}"
  --env "CMUX_CLOUD_VM_BRIDGE_BASE_URL=${CMUX_CLOUD_VM_BRIDGE_BASE_URL}"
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
