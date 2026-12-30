#!/usr/bin/env bash
# strip-release-bundle.sh removes LC_ATOM_INFO (mergeable-library link data,
# read only by a static link) from bundled frameworks and keeps their symbols.
# Sentry.framework ships 6.6 MB of it in a 9.7 MB binary (nightly-next,
# 2026-10-20). Builds a real mergeable dylib with clang, so it needs macOS.
set -euo pipefail

if [ "$(uname -s)" != Darwin ]; then
  echo "skip: needs macOS (clang -make_mergeable, otool, codesign)"
  exit 0
fi

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

APP="$TMP_DIR/cmux.app"
FW="$APP/Contents/Frameworks/Mergeable.framework"
mkdir -p "$APP/Contents/Resources" "$FW/Versions/A"
ln -s A "$FW/Versions/Current"
ln -s Versions/Current/Mergeable "$FW/Mergeable"

cat > "$TMP_DIR/m.c" <<'EOF'
int mergeable_add(int x) { return x + 1; }
static int helper(int x) { return x * 3; }
int mergeable_mul(int x) { return helper(x); }
EOF
clang -dynamiclib -install_name @rpath/Mergeable.framework/Versions/A/Mergeable \
  -o "$FW/Versions/A/Mergeable" "$TMP_DIR/m.c" -Wl,-make_mergeable
codesign -f -s - "$FW/Versions/A/Mergeable" >/dev/null 2>&1

atom_info() { otool -l "$1" | grep -c LC_ATOM_INFO || true; }
[ "$(atom_info "$FW/Versions/A/Mergeable")" = 1 ] || { echo "fixture has no LC_ATOM_INFO" >&2; exit 1; }
before="$(stat -f%z "$FW/Versions/A/Mergeable")"

/bin/bash "$ROOT/scripts/strip-release-bundle.sh" "$APP" > "$TMP_DIR/out.log"

after="$(stat -f%z "$FW/Versions/A/Mergeable")"
if [ "$(atom_info "$FW/Versions/A/Mergeable")" != 0 ]; then
  echo "expected LC_ATOM_INFO to be removed from the bundled framework" >&2
  cat "$TMP_DIR/out.log" >&2
  exit 1
fi
[ "$after" -lt "$before" ] || { echo "expected the framework to shrink ($before -> $after)" >&2; exit 1; }
# The exported symbols stay: the framework still links and resolves, while non-global local symbols are stripped.
nm -gU "$FW/Versions/A/Mergeable" | grep -q '_mergeable_add' || { echo "exported symbol was stripped" >&2; exit 1; }
if nm "$FW/Versions/A/Mergeable" | grep -q ' _helper$'; then
  echo "expected non-global local symbol _helper to be stripped" >&2
  exit 1
fi
# The top-level symlink is not stripped twice.
[ -L "$FW/Mergeable" ] || { echo "framework symlink was replaced" >&2; exit 1; }
# A second run leaves the stripped framework as it is.
/bin/bash "$ROOT/scripts/strip-release-bundle.sh" "$APP" > /dev/null
[ "$(stat -f%z "$FW/Versions/A/Mergeable")" = "$after" ] || { echo "second strip changed the framework" >&2; exit 1; }
# Sentry.framework without LC_ATOM_INFO still strips non-global local symbols while keeping exports and LC_UUID.
SENTRY_FW="$APP/Contents/Frameworks/Sentry.framework"
mkdir -p "$SENTRY_FW/Versions/A"
ln -s A "$SENTRY_FW/Versions/Current"
ln -s Versions/Current/Sentry "$SENTRY_FW/Sentry"
cat > "$TMP_DIR/s.c" <<'EOF'
int sentry_init(int x) { return x + 7; }
static int sentry_local_helper(int x) { return x * 5; }
int sentry_capture(int x) { return sentry_local_helper(x); }
EOF
clang -dynamiclib -install_name @rpath/Sentry.framework/Versions/A/Sentry \
  -o "$SENTRY_FW/Versions/A/Sentry" "$TMP_DIR/s.c"
codesign -f -s - "$SENTRY_FW/Versions/A/Sentry" >/dev/null 2>&1
[ "$(atom_info "$SENTRY_FW/Versions/A/Sentry")" = 0 ] || { echo "non-mergeable Sentry fixture unexpectedly has LC_ATOM_INFO" >&2; exit 1; }
sentry_uuid_before="$(otool -l "$SENTRY_FW/Versions/A/Sentry" | awk "/cmd LC_UUID/{f=1} f&&/uuid/{print \$2; exit}")"
sentry_before="$(stat -f%z "$SENTRY_FW/Versions/A/Sentry")"

/bin/bash "$ROOT/scripts/strip-release-bundle.sh" "$APP" > "$TMP_DIR/out2.log"

sentry_after="$(stat -f%z "$SENTRY_FW/Versions/A/Sentry")"
sentry_uuid_after="$(otool -l "$SENTRY_FW/Versions/A/Sentry" | awk "/cmd LC_UUID/{f=1} f&&/uuid/{print \$2; exit}")"
[ "$sentry_after" -le "$sentry_before" ] || { echo "expected Sentry to shrink or stay smaller ($sentry_before -> $sentry_after)" >&2; exit 1; }
[ "$sentry_uuid_before" = "$sentry_uuid_after" ] || { echo "Sentry LC_UUID changed ($sentry_uuid_before -> $sentry_uuid_after)" >&2; exit 1; }
nm -gU "$SENTRY_FW/Versions/A/Sentry" | grep -q "_sentry_init" || { echo "exported Sentry symbol was stripped" >&2; exit 1; }
if nm "$SENTRY_FW/Versions/A/Sentry" | grep -q " _sentry_local_helper$"; then
  echo "expected non-global local symbol _sentry_local_helper to be stripped from non-mergeable Sentry.framework" >&2
  exit 1
fi
[ -L "$SENTRY_FW/Sentry" ] || { echo "Sentry framework symlink was replaced" >&2; exit 1; }
/bin/bash "$ROOT/scripts/strip-release-bundle.sh" "$APP" > /dev/null
[ "$(stat -f%z "$SENTRY_FW/Versions/A/Sentry")" = "$sentry_after" ] || { echo "second strip changed non-mergeable Sentry" >&2; exit 1; }
echo "ok: LC_ATOM_INFO removed ($before -> $after bytes) and non-mergeable Sentry stripped ($sentry_before -> $sentry_after bytes), symbols kept"
