#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"

cd "$PROJECT_DIR"

hash_stdin() {
  python3 -I -c 'import hashlib,sys
h=hashlib.sha256()
r=sys.stdin.buffer.read
for c in iter(lambda: r(1048576), b""):
    h.update(c)
print(h.hexdigest())'
}

hash_file() {
  python3 -I - "$1" <<'PY'
import hashlib, sys
h = hashlib.sha256()
with open(sys.argv[1], "rb") as f:
    for chunk in iter(lambda: f.read(1048576), b""):
        h.update(chunk)
print(h.hexdigest())
PY
}

lookup_pinned_ghosttykit_sha256() {
  local ghostty_sha="$1"
  local checksums_file="$2"
  awk -v sha="$ghostty_sha" '
    $1 == sha {
      print $2
      found = 1
      exit
    }
    END {
      if (!found) {
        exit 1
      }
    }
  ' "$checksums_file"
}

validate_bridge_header() {
  local path="$1"
  [[ -f "$path" && "$(<"$path")" == *'#include "ghostty/include/ghostty.h"'* ]]
}

if [[ ! -d "$PROJECT_DIR/ghostty" ]]; then
  echo "error: ghostty submodule is missing. Run ./scripts/setup.sh first." >&2
  exit 1
fi

# shellcheck source=/dev/null
source "$SCRIPT_DIR/ghostty-zig-version.sh"

if [[ ! -f "$PROJECT_DIR/ghostty/include/ghostty.h" ]]; then
  echo "error: ghostty/include/ghostty.h is missing. Run ./scripts/setup.sh first." >&2
  exit 1
fi

if ! validate_bridge_header "$PROJECT_DIR/ghostty.h"; then
  echo "error: ghostty.h no longer points at ghostty/include/ghostty.h." >&2
  echo "Restore the bridge header so Xcode uses Ghostty's canonical C API." >&2
  exit 1
fi

GHOSTTY_SHA="$(git -C ghostty rev-parse HEAD)"
GHOSTTYKIT_CRASH_REPORT_SUBDIR="${CMUX_GHOSTTYKIT_CRASH_REPORT_SUBDIR:-cmux/crash}"
# cmux owns process-wide crash capture through Sentry Cocoa. Linking Ghostty's
# native Sentry as well creates a second global crash handler and starts its
# environment-reading init thread during Ghostty locale mutation.
GHOSTTYKIT_BUILD_FLAVOR="crashsubdir-$(printf '%s' "$GHOSTTYKIT_CRASH_REPORT_SUBDIR" | tr '/=' '--')-sentry-off-noi18n-v2"
GHOSTTY_CLEAN_KEY="${GHOSTTY_SHA}-${GHOSTTYKIT_BUILD_FLAVOR}"
GHOSTTY_KEY="$GHOSTTY_CLEAN_KEY"
UNTRACKED_FILES="$(git -C ghostty ls-files --others --exclude-standard)"
if ! git -C ghostty diff --quiet --ignore-submodules=all HEAD -- || [[ -n "$UNTRACKED_FILES" ]]; then
  DIRTY_HASH="$(
    git -C ghostty diff --binary HEAD -- . | python3 -I - "$GHOSTTY_SHA" "$PROJECT_DIR/ghostty" "$UNTRACKED_FILES" <<'PY'
import hashlib, os, sys

head_sha, ghostty_dir, untracked_raw = sys.argv[1:4]
h = hashlib.sha256()
h.update(f"head={head_sha}\n".encode("utf-8"))
read = sys.stdin.buffer.read
for chunk in iter(lambda: read(1048576), b""):
    h.update(chunk)
if untracked_raw:
    h.update(b"\n--untracked--\n")
    for rel in untracked_raw.splitlines():
        if not rel:
            continue
        h.update(f"path={rel}\n".encode("utf-8", "surrogateescape"))
        fh = hashlib.sha256()
        with open(os.path.join(ghostty_dir, rel), "rb") as uf:
            for chunk in iter(lambda: uf.read(1048576), b""):
                fh.update(chunk)
        h.update((fh.hexdigest() + "\n").encode("ascii"))
print(h.hexdigest())
PY
  )"
  GHOSTTY_KEY="${GHOSTTY_CLEAN_KEY}-dirty-${DIRTY_HASH}"
fi

CACHE_ROOT="${CMUX_GHOSTTYKIT_CACHE_DIR:-$HOME/.cache/cmux/ghosttykit}"
CACHE_DIR="$CACHE_ROOT/$GHOSTTY_KEY"
CACHE_XCFRAMEWORK="$CACHE_DIR/GhosttyKit.xcframework"
LOCAL_XCFRAMEWORK="$PROJECT_DIR/ghostty/macos/GhosttyKit.xcframework"
LOCAL_KEY_STAMP="$LOCAL_XCFRAMEWORK/.ghostty_state_key"
LEGACY_LOCAL_SHA_STAMP="$LOCAL_XCFRAMEWORK/.ghostty_sha"
LOCK_DIR="$CACHE_ROOT/$GHOSTTY_KEY.lock"
GHOSTTYKIT_CHECKSUMS_FILE="${CMUX_GHOSTTYKIT_CHECKSUMS_FILE:-$SCRIPT_DIR/ghosttykit-checksums.txt}"
GHOSTTYKIT_ARCHIVE_VALIDATOR="${CMUX_GHOSTTYKIT_ARCHIVE_VALIDATOR:-$SCRIPT_DIR/validate-xcframework-archive.py}"

mkdir -p "$CACHE_ROOT"

echo "==> Ghostty build key: $GHOSTTY_KEY"

LOCK_TIMEOUT=300
LOCK_START=$SECONDS
LOCK_MKDIR_ERR=""
LOCK_ACQUIRED=0
cleanup_lock() {
  if [[ "$LOCK_ACQUIRED" == "1" ]]; then
    rmdir "$LOCK_DIR" >/dev/null 2>&1 || true
  fi
}
trap cleanup_lock EXIT
print_sanitized_lock_error() {
  [[ -n "$LOCK_MKDIR_ERR" ]] || return 0

  local line
  while IFS= read -r line; do
    line="${line//$LOCK_DIR/<GhosttyKit cache lock>}"
    line="${line//$CACHE_ROOT/<GhosttyKit cache>}"
    if [[ -n "${HOME:-}" ]]; then
      line="${line//$HOME/~}"
    fi
    printf '  %s\n' "$line" >&2
  done < <(printf '%s\n' "$LOCK_MKDIR_ERR")
}
lock_mkdir_failed_because_contention() {
  if [[ -d "$LOCK_DIR" ]]; then
    return 0
  fi
  [[ ! -e "$LOCK_DIR" && "$LOCK_MKDIR_ERR" =~ [Ff]ile[[:space:]]exists ]]
}
while true; do
  if LOCK_MKDIR_ERR="$(mkdir "$LOCK_DIR" 2>&1)"; then
    LOCK_ACQUIRED=1
    break
  fi
  if ! lock_mkdir_failed_because_contention; then
    echo "error: could not create the GhosttyKit cache lock." >&2
    echo "The underlying mkdir command failed while creating the lock directory." >&2
    print_sanitized_lock_error
    echo "Check that the GhosttyKit cache directory is writable." >&2
    exit 1
  fi
  if (( SECONDS - LOCK_START > LOCK_TIMEOUT )); then
    echo "==> Lock stale (>${LOCK_TIMEOUT}s), removing and retrying..."
    if ! rmdir "$LOCK_DIR" 2>/dev/null; then
      # Another waiter may have won the race and removed the stale lock.
      # Retry the acquisition in that case; report any genuine removal error.
      if [[ ! -e "$LOCK_DIR" ]]; then
        continue
      fi
      echo "error: the stale GhosttyKit cache lock could not be removed automatically." >&2
      echo "Check for another setup process, then remove the stale .lock directory under the GhosttyKit cache." >&2
      exit 1
    fi
    continue
  fi
  echo "==> Waiting for GhosttyKit cache lock for $GHOSTTY_KEY..."
  sleep 1
done

try_fetch_prebuilt_xcframework() {
  # Only attempt when Ghostty submodule is clean — dirty trees won't match any
  # published release. Opt-out via CMUX_GHOSTTYKIT_NO_PREBUILT=1.
  #
  # Trust model: only install prebuilt artifacts whose SHA256 is pinned in the
  # reviewed checksum manifest for the current ghostty submodule commit.
  # Unpinned or mismatched artifacts fall back to a local ReleaseFast build.
  if [[ "$GHOSTTY_KEY" != "$GHOSTTY_CLEAN_KEY" ]]; then
    return 1
  fi
  if [[ "${CMUX_GHOSTTYKIT_NO_PREBUILT:-0}" == "1" ]]; then
    return 1
  fi
  if ! command -v curl >/dev/null 2>&1; then
    return 1
  fi

  local url="https://github.com/manaflow-ai/ghostty/releases/download/xcframework-${GHOSTTY_CLEAN_KEY}/GhosttyKit.xcframework.tar.gz"
  if [[ ! -f "$GHOSTTYKIT_CHECKSUMS_FILE" ]]; then
    echo "==> Missing GhosttyKit checksum manifest; falling back to local build." >&2
    return 1
  fi

  local expected_sha
  if ! expected_sha="$(lookup_pinned_ghosttykit_sha256 "$GHOSTTY_SHA" "$GHOSTTYKIT_CHECKSUMS_FILE" 2>/dev/null)"; then
    echo "==> No pinned GhosttyKit checksum for ${GHOSTTY_SHA:0:12}; falling back to local build." >&2
    return 1
  fi

  local tmp_dir tmp_tar tmp_extract actual_sha
  tmp_dir="$(mktemp -d "$CACHE_ROOT/.ghosttykit-prebuilt.XXXXXX")"
  tmp_tar="$tmp_dir/GhosttyKit.xcframework.tar.gz"
  tmp_extract="$tmp_dir/extract"
  mkdir -p "$tmp_extract"
  echo "==> Fetching prebuilt GhosttyKit.xcframework for ${GHOSTTY_SHA:0:12}..."
  if ! curl -fSL --connect-timeout 10 --max-time 300 --retry 3 --retry-delay 2 --retry-all-errors -o "$tmp_tar" "$url"; then
    rm -rf "$tmp_dir"
    echo "==> Prebuilt xcframework not available; falling back to local build."
    return 1
  fi

  actual_sha="$(hash_file "$tmp_tar")"
  if [[ "$actual_sha" != "$expected_sha" ]]; then
    rm -rf "$tmp_dir"
    echo "==> Prebuilt xcframework checksum mismatch; falling back to local build." >&2
    echo "    expected: $expected_sha" >&2
    echo "    actual:   $actual_sha" >&2
    return 1
  fi

  if ! python3 "$GHOSTTYKIT_ARCHIVE_VALIDATOR" "$tmp_tar"; then
    rm -rf "$tmp_dir"
    echo "==> Prebuilt xcframework archive failed validation; falling back to local build." >&2
    return 1
  fi

  if ! tar --no-same-owner -xzf "$tmp_tar" -C "$tmp_extract"; then
    rm -rf "$tmp_dir"
    echo "==> Failed to extract verified prebuilt xcframework; falling back to local build." >&2
    return 1
  fi

  local extracted="$tmp_extract/GhosttyKit.xcframework"
  if [[ ! -d "$extracted" ]]; then
    rm -rf "$tmp_dir"
    echo "==> Prebuilt archive did not contain GhosttyKit.xcframework; falling back." >&2
    return 1
  fi

  mkdir -p "$(dirname "$LOCAL_XCFRAMEWORK")"
  rm -rf "$LOCAL_XCFRAMEWORK"
  mv "$extracted" "$LOCAL_XCFRAMEWORK"
  rm -rf "$tmp_dir"
  echo "$GHOSTTY_KEY" > "$LOCAL_KEY_STAMP"
  echo "$GHOSTTY_SHA" > "$LEGACY_LOCAL_SHA_STAMP"
  return 0
}

if [[ -d "$CACHE_XCFRAMEWORK" ]]; then
  echo "==> Reusing cached GhosttyKit.xcframework"
else
  LOCAL_KEY=""
  if [[ -f "$LOCAL_KEY_STAMP" ]]; then
    LOCAL_KEY="$(<"$LOCAL_KEY_STAMP")"
  elif [[ -f "$LEGACY_LOCAL_SHA_STAMP" ]]; then
    LOCAL_KEY="$(<"$LEGACY_LOCAL_SHA_STAMP")"
  fi

  try_hydrate_prism_xcframework() {
    if [[ "${CMUX_GHOSTTYKIT_NO_PRISM_CACHE:-0}" == "1" ]]; then
      return 1
    fi
    local prism_hydrate="$SCRIPT_DIR/dev/prism-hydrate-artifacts.py"
    if [[ ! -f "$prism_hydrate" ]] || ! command -v python3 >/dev/null 2>&1; then
      return 1
    fi
    mkdir -p "$(dirname "$LOCAL_XCFRAMEWORK")"
    if python3 -I "$prism_hydrate" hydrate --artifact ghosttykit --repo "$PROJECT_DIR" --key "$GHOSTTY_KEY" --dest "$LOCAL_XCFRAMEWORK" --strict --json >/dev/null 2>&1         && [[ -f "$LOCAL_XCFRAMEWORK/Info.plist" ]]; then
      echo "$GHOSTTY_KEY" > "$LOCAL_KEY_STAMP"
      echo "$GHOSTTY_SHA" > "$LEGACY_LOCAL_SHA_STAMP"
      return 0
    fi
    return 1
  }

  HYDRATED_FROM_PRISM=0
  if [[ -d "$LOCAL_XCFRAMEWORK" && "$LOCAL_KEY" == "$GHOSTTY_KEY" ]]; then
    echo "==> Seeding cache from existing local GhosttyKit.xcframework (build key matches)"
  elif try_hydrate_prism_xcframework; then
    HYDRATED_FROM_PRISM=1
    echo "==> Seeding cache from Prism CAS GhosttyKit.xcframework"
  elif try_fetch_prebuilt_xcframework; then
    echo "==> Seeding cache from prebuilt GhosttyKit.xcframework"
  else
    ghostty_require_compatible_zig "$PROJECT_DIR"
    echo "==> Building GhosttyKit.xcframework (this may take a few minutes)..."
    if [[ -x "$SCRIPT_DIR/ensure-metal-toolchain.sh" ]]; then
      "$SCRIPT_DIR/ensure-metal-toolchain.sh"
    fi
    # Ghostty's packages from our mirror first, under bounded retries, so the
    # build never fetches from deps.files.ghostty.org itself (one failed TLS
    # handshake there failed nightly-next run 45594076083). In CI a failure
    # stops here; on a dev Mac the build fetches what is still missing.
    if [[ "${CMUX_GHOSTTY_PREFETCH:-1}" != 0 ]] && ! "$SCRIPT_DIR/cmux-next/zig-fetch-all.sh" ghostty; then
      [[ "${CI:-}" != true ]] || { echo "error: could not put Ghostty's Zig packages in the cache from the mirror" >&2; exit 1; }
      echo "warning: Ghostty Zig package prefetch failed; the build fetches what it lacks" >&2
    fi
    (
      cd ghostty
      # -Di18n=false: compiling Ghostty's .po catalogs needs gettext's
      # msgfmt, which not every builder has, and cmux never bundles the
      # resulting .mo files (they only install into Ghostty's own app
      # bundle, skipped by -Demit-macos-app=false). Runtime lookups are
      # comptime-gated to return the msgid, which is what cmux shipped
      # all along.
      zig build \
        -Dcrash-report-subdir="$GHOSTTYKIT_CRASH_REPORT_SUBDIR" \
        -Dsentry=false \
        -Di18n=false \
        -Demit-macos-app=false \
        -Demit-xcframework=true \
        -Dxcframework-target=universal \
        -Doptimize=ReleaseFast
    )
    echo "$GHOSTTY_KEY" > "$LOCAL_KEY_STAMP"
    echo "$GHOSTTY_SHA" > "$LEGACY_LOCAL_SHA_STAMP"
  fi

  if [[ ! -d "$LOCAL_XCFRAMEWORK" ]]; then
    echo "Error: GhosttyKit.xcframework not found at $LOCAL_XCFRAMEWORK" >&2
    exit 1
  fi

  TMP_DIR="$(mktemp -d "$CACHE_ROOT/.ghosttykit-tmp.XXXXXX")"
  mkdir -p "$CACHE_DIR"
  if [[ "${OSTYPE:-}" == darwin* ]]; then
    /bin/cp -cR "$LOCAL_XCFRAMEWORK" "$TMP_DIR/GhosttyKit.xcframework" 2>/dev/null || cp -R "$LOCAL_XCFRAMEWORK" "$TMP_DIR/GhosttyKit.xcframework"
  else
    cp -R "$LOCAL_XCFRAMEWORK" "$TMP_DIR/GhosttyKit.xcframework"
  fi
  rm -rf "$CACHE_XCFRAMEWORK" "$CACHE_DIR/.ranlib-stamp"
  mv "$TMP_DIR/GhosttyKit.xcframework" "$CACHE_XCFRAMEWORK"
  rmdir "$TMP_DIR"
  echo "==> Cached GhosttyKit.xcframework at $CACHE_XCFRAMEWORK"
  if [[ "$HYDRATED_FROM_PRISM" != "1" && "${CMUX_GHOSTTYKIT_NO_PRISM_CACHE:-0}" != "1" && -f "$SCRIPT_DIR/dev/prism-hydrate-artifacts.py" ]] && command -v python3 >/dev/null 2>&1; then
    python3 -I "$SCRIPT_DIR/dev/prism-hydrate-artifacts.py" publish --artifact ghosttykit --repo "$PROJECT_DIR" --key "$GHOSTTY_KEY" --src "$CACHE_XCFRAMEWORK" --json >/dev/null 2>&1 || true
  fi
fi

ranlib_state_sig() {
  python3 -I - "$1" "$2" <<'PYSTAT'
import os, sys
tool, archive = sys.argv[1], sys.argv[2]
ts = os.stat(tool)
as_ = os.stat(archive)
print(f"{tool}|{ts.st_size}:{ts.st_mtime_ns}|{as_.st_size}:{as_.st_mtime_ns}")
PYSTAT
}

MACOS_ARCHIVE="$CACHE_XCFRAMEWORK/macos-arm64_x86_64/libghostty.a"
RANLIB_STAMP="$CACHE_DIR/.ranlib-stamp"
if [[ -f "$MACOS_ARCHIVE" ]]; then
  # Xcode 26 can fail to resolve symbols from Ghostty's universal static archive
  # until its ranlib index is refreshed after build or copy. Record a stamp for
  # (ranlib binary, archive size+mtime) so warm reuses skip in-place ranlib:
  # avoiding unnecessary archive mtime bumps (which force Xcode to relink) and
  # concurrent ranlib-vs-linker races across worktrees sharing this cache.
  if ! command -v xcrun >/dev/null 2>&1; then
    echo "error: xcrun is required to refresh libghostty archive index." >&2
    exit 1
  fi
  if ! XCODE_RANLIB="$(xcrun --find ranlib 2>/dev/null)"; then
    echo "error: could not locate ranlib via xcrun." >&2
    exit 1
  fi
  ranlib_sig="$(ranlib_state_sig "$XCODE_RANLIB" "$MACOS_ARCHIVE")"
  if [[ -f "$RANLIB_STAMP" && "$(<"$RANLIB_STAMP")" == "$ranlib_sig" ]]; then
    echo "==> Reusing indexed libghostty archive"
  else
    echo "==> Refreshing libghostty archive index..."
    "$XCODE_RANLIB" "$MACOS_ARCHIVE"
    updated_ranlib_sig="$(ranlib_state_sig "$XCODE_RANLIB" "$MACOS_ARCHIVE")"
    printf '%s\n' "$updated_ranlib_sig" > "$RANLIB_STAMP.tmp.$$"
    mv -f "$RANLIB_STAMP.tmp.$$" "$RANLIB_STAMP"
  fi
fi

# Re-linking an unchanged target gives the link and the checkout root new mtimes, and Xcode then
# re-plans the build (a new build description) and recopies every resource bundle.
if [[ -L GhosttyKit.xcframework && "$(readlink GhosttyKit.xcframework)" == "$CACHE_XCFRAMEWORK" ]]; then
  echo "==> GhosttyKit.xcframework already links to $CACHE_XCFRAMEWORK"
else
  echo "==> Creating symlink for GhosttyKit.xcframework..."
  ln -sfn "$CACHE_XCFRAMEWORK" GhosttyKit.xcframework
fi
