#!/usr/bin/env bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/stop-app-instances.sh
source "$SCRIPT_DIR/lib/stop-app-instances.sh"

APP_NAME="cmux STAGING"
BUNDLE_ID="com.cmuxterm.app.staging"
BASE_APP_NAME="cmux"
DERIVED_DATA=""
NAME_SET=0
BUNDLE_SET=0
DERIVED_SET=0
TAG=""
# Matches CmuxStateDirectory (non-TCC ~/.local/state/cmux) where the app/CLI now
# read the last-socket-path markers (https://github.com/manaflow-ai/cmux/issues/5146).
# Resolve the real account home via getpwuid (the same syscall
# homeDirectoryForCurrentUser uses) rather than $HOME, which a shell can override.
# perl ships with macOS and returns the full home path even when it contains spaces;
# `dscl ... | awk` mis-parses such paths because dscl wraps a value with spaces onto
# a second line. `|| true` keeps the lookup from aborting the script under
# `set -euo pipefail`; an empty result falls back to $HOME.
_cmux_account_home="$(perl -e 'print((getpwuid($<))[7])' 2>/dev/null || true)"
LAST_SOCKET_PATH_DIR="${_cmux_account_home:-$HOME}/.local/state/cmux"

write_last_socket_path() {
  local socket_path="$1"
  local marker_name="staging-last-socket-path"
  local tmp_marker="/tmp/cmux-staging-last-socket-path"
  if [[ -n "${STAGING_SLUG:-}" ]]; then
    marker_name="staging-${STAGING_SLUG}-last-socket-path"
    tmp_marker="/tmp/cmux-staging-${STAGING_SLUG}-last-socket-path"
  fi
  mkdir -p "$LAST_SOCKET_PATH_DIR"
  echo "$socket_path" > "${LAST_SOCKET_PATH_DIR}/${marker_name}" || true
  echo "$socket_path" > "$tmp_marker" || true
}

# The control socket the staging app listens on (per-build isolation,
# cx-is1kf.4; CmuxNextCompat BuildIdentity+AppNames.swift, Rust
# build_identity.rs, vectors schemas/build-identity/vectors.json): the untagged
# staging build keeps cmux-staging.sock; a tagged one
# (com.cmuxterm.app.staging.<tag>) has cmux-staging--<key hash>.sock, the key
# being the bundle id (plus --<fnv1a32 of the id> when it is not a path
# component). Both live in the account's ~/.local/state/cmux unless the path
# is too long for sun_path (ControlSocketPath.moved). The app ignores an
# inherited CMUX_SOCKET_PATH, so this must name the socket the app picks.
staging_control_socket() {
  python3 -I - "$1" "${_cmux_account_home:-$HOME}" <<'PY'
import sys
bundle, home = sys.argv[1], sys.argv[2]

def fnv1a32(text):
    value = 0x811C9DC5
    for byte in text.encode():
        value = ((value ^ byte) * 0x01000193) & 0xFFFFFFFF
    return "%08x" % value

def component(raw):
    out = ""
    for ch in raw:
        if ch.isascii() and (ch.isalnum() or ch in "._"):
            out += ch
        elif not out.endswith("-"):
            out += "-"
    return out.strip("-.") or None

if bundle == "com.cmuxterm.app.staging":
    name = "cmux-staging.sock"
else:
    key = component(bundle)
    key = key if key == bundle else "%s--%s" % (key or "unbundled", fnv1a32(bundle))
    name = "cmux-staging--%s.sock" % fnv1a32(key)
moved = home + "/.local/state/cmux/" + name
print(moved if len(moved.encode()) <= 103 else "/tmp/" + name)
PY
}

staging_slug_from_bundle_id() {
  local bundle_id="$1"
  local suffix=""
  if [[ "$bundle_id" == "com.cmuxterm.app.staging."* ]]; then
    suffix="${bundle_id#com.cmuxterm.app.staging.}"
  fi
  sanitize_path "$suffix"
}

usage() {
  cat <<'EOF'
Usage: ./scripts/reloads.sh [options]

Release build with isolated "cmux STAGING" identity. Runs side-by-side with
the production cmux app.

Options:
  --tag <name>           Short tag for parallel builds (e.g., feature-xyz-lol).
                         Sets app name, bundle id, and derived data path unless overridden.
  --name <app name>      Override app display/bundle name.
  --bundle-id <id>       Override bundle identifier.
  --derived-data <path>  Override derived data path.
  -h, --help             Show this help.
EOF
}

sanitize_bundle() {
  local raw="$1"
  local cleaned
  cleaned="$(echo "$raw" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9]+/./g; s/^\\.+//; s/\\.+$//; s/\\.+/./g')"
  if [[ -z "$cleaned" ]]; then
    cleaned="agent"
  fi
  echo "$cleaned"
}

sanitize_path() {
  local raw="$1"
  local cleaned
  cleaned="$(echo "$raw" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9]+/-/g; s/^-+//; s/-+$//; s/-+/-/g')"
  echo "$cleaned"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --tag)
      TAG="${2:-}"
      if [[ -z "$TAG" ]]; then
        echo "error: --tag requires a value" >&2
        exit 1
      fi
      shift 2
      ;;
    --name)
      APP_NAME="${2:-}"
      if [[ -z "$APP_NAME" ]]; then
        echo "error: --name requires a value" >&2
        exit 1
      fi
      NAME_SET=1
      shift 2
      ;;
    --bundle-id)
      BUNDLE_ID="${2:-}"
      if [[ -z "$BUNDLE_ID" ]]; then
        echo "error: --bundle-id requires a value" >&2
        exit 1
      fi
      BUNDLE_SET=1
      shift 2
      ;;
    --derived-data)
      DERIVED_DATA="${2:-}"
      if [[ -z "$DERIVED_DATA" ]]; then
        echo "error: --derived-data requires a value" >&2
        exit 1
      fi
      DERIVED_SET=1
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

if [[ -n "$TAG" ]]; then
  TAG_ID="$(sanitize_bundle "$TAG")"
  TAG_SLUG="$(sanitize_path "$TAG")"
  if [[ -z "$TAG_SLUG" ]]; then
    echo "error: --tag must contain at least one alphanumeric character" >&2
    exit 1
  fi
  if [[ "$NAME_SET" -eq 0 ]]; then
    APP_NAME="cmux STAGING ${TAG}"
  fi
  if [[ "$BUNDLE_SET" -eq 0 ]]; then
    BUNDLE_ID="com.cmuxterm.app.staging.${TAG_ID}"
  fi
  if [[ "$DERIVED_SET" -eq 0 ]]; then
    DERIVED_DATA="/tmp/cmux-staging-${TAG_SLUG}"
  fi
fi

# staging_control_socket knows only staging identities; another bundle id
# would get a socket name its app never uses.
if [[ ! "$BUNDLE_ID" =~ ^com\.cmuxterm\.app\.staging(\.[A-Za-z0-9._-]+)?$ ]]; then
  echo "error: --bundle-id must be com.cmuxterm.app.staging or com.cmuxterm.app.staging.<tag> (got '$BUNDLE_ID')" >&2
  exit 1
fi

XCODEBUILD_ARGS=(
  -project cmux.xcodeproj
  -scheme cmux
  -skipPackagePluginValidation
  -configuration Release
  -destination 'platform=macOS'
)
if [[ -n "$DERIVED_DATA" ]]; then
  XCODEBUILD_ARGS+=(-derivedDataPath "$DERIVED_DATA")
fi
if [[ -z "$TAG" ]]; then
  XCODEBUILD_ARGS+=(
    INFOPLIST_KEY_CFBundleName="$APP_NAME"
    INFOPLIST_KEY_CFBundleDisplayName="$APP_NAME"
    PRODUCT_BUNDLE_IDENTIFIER="$BUNDLE_ID"
  )
fi
# A staging app never claims http/https at Default rank (Resources/Info.plist;
# tests/test_web_url_handler_rank.py). Every bundle id here is a staging one.
XCODEBUILD_ARGS+=(CMUX_WEB_URL_HANDLER_RANK=Alternate)
if [[ -f "$SCRIPT_DIR/cmux-next/lib/swift-size-opt.sh" ]]; then
  # Match reload.sh --release, Nightly, RC, and Release (-Osize with hot targets at -O)
  # so Staging Release builds share Xcode compilation cache keys across channels.
  # shellcheck source=scripts/cmux-next/lib/swift-size-opt.sh
  source "$SCRIPT_DIR/cmux-next/lib/swift-size-opt.sh"
  while IFS= read -r _size_opt_arg; do
    XCODEBUILD_ARGS+=("$_size_opt_arg")
  done < <(swift_size_opt_xcodebuild_args)
fi
XCODEBUILD_ARGS+=(build)

# The Release configuration bundles the pinned cmux-tui by default and fails
# when that pin is not downloaded; it never falls back to an older client. A
# local Release build runs this checkout's own cmux-tui instead (tree mode, as
# reload.sh --release does), fetched before the build (public URL, sha256-checked).
export CMUX_NEXT_TUI_MODE="${CMUX_NEXT_TUI_MODE:-tree}"
if [[ -z "${CMUX_NEXT_TUI_BIN:-}" && "$CMUX_NEXT_TUI_MODE" != deferred ]]; then
  "$SCRIPT_DIR/cmux-next/pin-cmux-tui.sh" fetch
fi
# Scrub volatile non-build session/terminal/SSH variables (matching reload.sh) so
# SwiftPM does not bust its compiled manifest cache across sessions or tabs.
if command -v python3 >/dev/null 2>&1 && [[ -f "$SCRIPT_DIR/lib/xcodebuild_env.py" ]]; then
  python3 -c '
import os, sys
sys.path.insert(0, sys.argv[1])
import xcodebuild_env
clean_env = xcodebuild_env.scrub_xcodebuild_env(os.environ)
os.execvpe(sys.argv[2], sys.argv[2:], clean_env)
' "$SCRIPT_DIR/lib" xcodebuild "${XCODEBUILD_ARGS[@]}"
else
  xcodebuild "${XCODEBUILD_ARGS[@]}"
fi

FALLBACK_APP_NAME="$BASE_APP_NAME"
SEARCH_APP_NAME="$APP_NAME"
if [[ -n "$TAG" ]]; then
  SEARCH_APP_NAME="$BASE_APP_NAME"
fi
if [[ -n "$DERIVED_DATA" ]]; then
  APP_PATH="${DERIVED_DATA}/Build/Products/Release/${SEARCH_APP_NAME}.app"
  if [[ ! -d "${APP_PATH}" && "$SEARCH_APP_NAME" != "$FALLBACK_APP_NAME" ]]; then
    APP_PATH="${DERIVED_DATA}/Build/Products/Release/${FALLBACK_APP_NAME}.app"
  fi
else
  APP_BINARY="$(
    find "$HOME/Library/Developer/Xcode/DerivedData" -path "*/Build/Products/Release/${SEARCH_APP_NAME}.app/Contents/MacOS/${SEARCH_APP_NAME}" -print0 \
    | xargs -0 /usr/bin/stat -f "%m %N" 2>/dev/null \
    | sort -nr \
    | head -n 1 \
    | cut -d' ' -f2-
  )"
  if [[ -n "${APP_BINARY}" ]]; then
    APP_PATH="$(dirname "$(dirname "$(dirname "$APP_BINARY")")")"
  fi
  if [[ -z "${APP_PATH:-}" && "$SEARCH_APP_NAME" != "$FALLBACK_APP_NAME" ]]; then
    APP_BINARY="$(
      find "$HOME/Library/Developer/Xcode/DerivedData" -path "*/Build/Products/Release/${FALLBACK_APP_NAME}.app/Contents/MacOS/${FALLBACK_APP_NAME}" -print0 \
      | xargs -0 /usr/bin/stat -f "%m %N" 2>/dev/null \
      | sort -nr \
      | head -n 1 \
      | cut -d' ' -f2-
    )"
    if [[ -n "${APP_BINARY}" ]]; then
      APP_PATH="$(dirname "$(dirname "$(dirname "$APP_BINARY")")")"
    fi
  fi
fi
if [[ -z "${APP_PATH:-}" || ! -d "${APP_PATH}" ]]; then
  echo "${APP_NAME}.app not found in DerivedData" >&2
  exit 1
fi

# Staging always copies the built app and patches the plist to set an isolated
# socket path, bundle id, and display name. This prevents conflicts with the
# production cmux app.
STAGING_APP_PATH="$(dirname "$APP_PATH")/${APP_NAME}.app"
rm -rf "$STAGING_APP_PATH"
cp -R "$APP_PATH" "$STAGING_APP_PATH"
INFO_PLIST="$STAGING_APP_PATH/Contents/Info.plist"
if [[ -f "$INFO_PLIST" ]]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleName $APP_NAME" "$INFO_PLIST" 2>/dev/null \
    || /usr/libexec/PlistBuddy -c "Add :CFBundleName string $APP_NAME" "$INFO_PLIST"
  /usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName $APP_NAME" "$INFO_PLIST" 2>/dev/null \
    || /usr/libexec/PlistBuddy -c "Add :CFBundleDisplayName string $APP_NAME" "$INFO_PLIST"
  /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $BUNDLE_ID" "$INFO_PLIST" 2>/dev/null \
    || /usr/libexec/PlistBuddy -c "Add :CFBundleIdentifier string $BUNDLE_ID" "$INFO_PLIST"
  /usr/libexec/PlistBuddy -c "Set :CrProductDirName ${BUNDLE_ID}/Chromium" "$INFO_PLIST" 2>/dev/null \
    || /usr/libexec/PlistBuddy -c "Add :CrProductDirName string ${BUNDLE_ID}/Chromium" "$INFO_PLIST"

  # Record the staging build's own control socket in LSEnvironment and the
  # markers. The app picks its socket from its bundle id (LaunchIdentity), so
  # these name that socket for tools; they do not choose it.
  STAGING_SLUG="$(staging_slug_from_bundle_id "$BUNDLE_ID")"
  APP_SUPPORT_DIR="$HOME/Library/Application Support/cmux"
  if [[ -n "$STAGING_SLUG" ]]; then
    CMUXD_SOCKET="${APP_SUPPORT_DIR}/cmuxd-${STAGING_SLUG}.sock"
  else
    CMUXD_SOCKET="${APP_SUPPORT_DIR}/cmuxd-staging.sock"
  fi
  CMUX_SOCKET_PATH_VALUE="$(staging_control_socket "$BUNDLE_ID")"
  write_last_socket_path "$CMUX_SOCKET_PATH_VALUE"
  /usr/libexec/PlistBuddy -c "Add :LSEnvironment dict" "$INFO_PLIST" 2>/dev/null || true
  /usr/libexec/PlistBuddy -c "Set :LSEnvironment:CMUX_BUNDLE_ID \"${BUNDLE_ID}\"" "$INFO_PLIST" 2>/dev/null \
    || /usr/libexec/PlistBuddy -c "Add :LSEnvironment:CMUX_BUNDLE_ID string \"${BUNDLE_ID}\"" "$INFO_PLIST"
  /usr/libexec/PlistBuddy -c "Set :LSEnvironment:CMUXD_UNIX_PATH \"${CMUXD_SOCKET}\"" "$INFO_PLIST" 2>/dev/null \
    || /usr/libexec/PlistBuddy -c "Add :LSEnvironment:CMUXD_UNIX_PATH string \"${CMUXD_SOCKET}\"" "$INFO_PLIST"
  /usr/libexec/PlistBuddy -c "Set :LSEnvironment:CMUX_SOCKET_PATH \"${CMUX_SOCKET_PATH_VALUE}\"" "$INFO_PLIST" 2>/dev/null \
    || /usr/libexec/PlistBuddy -c "Add :LSEnvironment:CMUX_SOCKET_PATH string \"${CMUX_SOCKET_PATH_VALUE}\"" "$INFO_PLIST"
  if [[ -S "$CMUXD_SOCKET" ]]; then
    for PID in $(lsof -t "$CMUXD_SOCKET" 2>/dev/null); do
      kill "$PID" 2>/dev/null || true
    done
    rm -f "$CMUXD_SOCKET"
  fi
  if [[ -S "$CMUX_SOCKET_PATH_VALUE" ]]; then
    rm -f "$CMUX_SOCKET_PATH_VALUE"
  fi
  /usr/bin/codesign --force --sign - --timestamp=none --generate-entitlement-der "$STAGING_APP_PATH" >/dev/null 2>&1 || true
fi
APP_PATH="$STAGING_APP_PATH"

# Kill any running staging instance; allow side-by-side with the main and dev apps.
cmux_stop_app_instances "$BUNDLE_ID" "${APP_NAME}.app/Contents/MacOS/${BASE_APP_NAME}"
CMUXD_SRC="$PWD/cmuxd/zig-out/bin/cmuxd"
if [[ -d "$PWD/cmuxd" ]]; then
  (cd "$PWD/cmuxd" && zig build -Doptimize=ReleaseFast)
fi
if [[ -x "$CMUXD_SRC" ]]; then
  BIN_DIR="$APP_PATH/Contents/Resources/bin"
  mkdir -p "$BIN_DIR"
  cp "$CMUXD_SRC" "$BIN_DIR/cmuxd"
  chmod +x "$BIN_DIR/cmuxd"
fi
# Avoid inheriting cmux/ghostty environment variables from the terminal that
# runs this script (often inside another cmux instance), which can cause
# socket and resource-path conflicts.
OPEN_CLEAN_ENV=(
  env
  -u CMUX_SOCKET_PATH
  -u CMUX_TAB_ID
  -u CMUX_PANEL_ID
  -u CMUXD_UNIX_PATH
  -u CMUX_TAG
  -u CMUX_BUNDLE_ID
  -u CMUX_SHELL_INTEGRATION
  -u GHOSTTY_BIN_DIR
  -u GHOSTTY_RESOURCES_DIR
  -u GHOSTTY_SHELL_FEATURES
  # Dev shells (including CI/Codex) often force-disable paging by exporting these.
  # Don't leak that into cmux, otherwise `git diff` won't page even with PAGER=less.
  -u GIT_PAGER
  -u GH_PAGER
  -u TERMINFO
  -u XDG_DATA_DIRS
)

# The launch environment names the staging build's own socket for tools in
# it; the app picks its socket from its bundle id and ignores this value.
PIDS_BEFORE=" $(pgrep -f "${APP_PATH}/Contents/MacOS/" | tr '\n' ' ') "
"${OPEN_CLEAN_ENV[@]}" CMUX_BUNDLE_ID="$BUNDLE_ID" CMUX_SOCKET_PATH="$CMUX_SOCKET_PATH_VALUE" CMUXD_UNIX_PATH="$CMUXD_SOCKET" open -g "$APP_PATH"

# Safety: ensure only one instance is running. With none running before, first wait (10s at
# most) until the launched one shows up; with one running, `open` activated it or registered
# the new launch before returning, so pgrep sees every instance now.
if [[ "$PIDS_BEFORE" == "  " ]]; then
  for _ in $(seq 1 100); do
    pgrep -f "${APP_PATH}/Contents/MacOS/" >/dev/null && break
    sleep 0.1
  done
fi
PIDS=($(pgrep -f "${APP_PATH}/Contents/MacOS/" || true))
if [[ "${#PIDS[@]}" -gt 1 ]]; then
  NEWEST_PID=""
  NEWEST_AGE=999999
  for PID in "${PIDS[@]}"; do
    AGE="$(ps -o etimes= -p "$PID" | tr -d ' ')"
    if [[ -n "$AGE" && "$AGE" -lt "$NEWEST_AGE" ]]; then
      NEWEST_AGE="$AGE"
      NEWEST_PID="$PID"
    fi
  done
  for PID in "${PIDS[@]}"; do
    if [[ "$PID" != "$NEWEST_PID" ]]; then
      kill "$PID" 2>/dev/null || true
    fi
  done
fi
