#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF2'
usage: verify-app-bundle-licenses.sh <app-path>
       verify-app-bundle-licenses.sh --source-facts <out-file>

Verifies that a built cmux app contains the canonical project GPL and its
third-party license notices before the app is placed in a distributed DMG:
every Mach-O file must map to its notices (scripts/cmux-next/notices/bundle-map.json).

The checks of the source tree (toolchain pins, Ghostty gitlinks) need git and
the ghostty-next submodule. --source-facts runs them and writes their results;
a signer, which has no checkout, reads that file from .signer/ beside scripts/
(or CMUX_LICENSE_SOURCE_FACTS). Why: docs/ci/nightly-workflow-notes/2026-12-14-signer-license-facts.md
EOF2
}

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
FACTS="${CMUX_LICENSE_SOURCE_FACTS:-$ROOT_DIR/.signer/license-source-facts.env}"

write_source_facts() {
  # The Rust and Zig standard library notices must match this checkout's
  # toolchain pins (rust-toolchain.toml files, Ghostty minimum_zig_version).
  if ! python3 "$ROOT_DIR/cmux-tui/build-support/notices/toolchains/toolchain_notices.py" check-repo --repo "$ROOT_DIR"; then
    echo "error: the Rust or Zig standard library notices do not match the toolchain pins" >&2
    return 1
  fi
  # A bundled Ghostty license tree must name the Ghostty revision of this checkout.
  local ghostty_revision vt_source vt_tree=""
  ghostty_revision="$(git -C "$ROOT_DIR" rev-parse --verify --quiet HEAD:ghostty 2>/dev/null)" || ghostty_revision=""
  # bin/cmux's libghostty-vt tree names the gitlink of the submodule that
  # ghostty-vt-sys's build.rs selects (check_ghostty_vt_notices.py).
  if vt_source="$(python3 "$ROOT_DIR/scripts/cmux-next/notices/check_ghostty_vt_notices.py" --repo "$ROOT_DIR" --print-source 2>/dev/null | sed -n 's/^libghostty-vt source: //p')" \
    && [[ -n "$vt_source" && "${vt_source%% *}" != ghostty ]]; then
    vt_tree="Contents/Resources/${vt_source%% *}-licenses=${vt_source##* }"
  fi
  printf 'toolchain_pins=ok\nghostty_revision=%s\nvt_tree=%s\n' "$ghostty_revision" "$vt_tree" > "$1"
}

if [[ $# -eq 2 && "$1" == --source-facts ]]; then
  write_source_facts "$2"
  echo "wrote license source facts: $2"
  exit 0
fi

if [[ $# -ne 1 ]]; then
  usage >&2
  exit 2
fi

APP_PATH="$1"
RESOURCES_PATH="$APP_PATH/Contents/Resources"
SOURCE_LICENSE="$ROOT_DIR/LICENSE"
BUNDLED_LICENSE="$RESOURCES_PATH/LICENSE"
BUNDLED_THIRD_PARTY="$RESOURCES_PATH/THIRD_PARTY_LICENSES.md"

if [[ ! -d "$APP_PATH/Contents" ]]; then
  echo "error: app bundle not found at $APP_PATH" >&2
  exit 1
fi

if [[ ! -s "$BUNDLED_LICENSE" ]]; then
  echo "error: cmux project license missing or empty at $BUNDLED_LICENSE" >&2
  exit 1
fi

if ! cmp -s "$SOURCE_LICENSE" "$BUNDLED_LICENSE"; then
  echo "error: bundled cmux project license differs from $SOURCE_LICENSE" >&2
  exit 1
fi

if [[ ! -s "$BUNDLED_THIRD_PARTY" ]]; then
  echo "error: third-party licenses missing or empty at $BUNDLED_THIRD_PARTY" >&2
  exit 1
fi

if [[ ! -f "$FACTS" ]]; then
  FACTS="$(mktemp)"
  trap 'rm -f "$FACTS"' EXIT
  write_source_facts "$FACTS" || exit 1
fi
fact() { sed -n "s/^$1=//p" "$FACTS" | tail -n 1; }
if [[ "$(fact toolchain_pins)" != ok ]]; then
  echo "error: $FACTS does not record passing toolchain pins" >&2
  exit 1
fi

# Every Mach-O in the bundle must map to its notices (scripts/cmux-next/notices/bundle-map.json).
check_args=()
ghostty_revision="$(fact ghostty_revision)"
[[ -z "$ghostty_revision" ]] || check_args+=(--ghostty-revision "$ghostty_revision")
vt_tree="$(fact vt_tree)"
[[ -z "$vt_tree" ]] || check_args+=(--tree-revision "$vt_tree")
if ! python3 "$ROOT_DIR/scripts/cmux-next/notices/check_bundle_notices.py" "$APP_PATH" ${check_args[@]+"${check_args[@]}"}; then
  echo "error: third-party notices do not cover every binary in $APP_PATH" >&2
  exit 1
fi

echo "verified app bundle licenses: $APP_PATH"
