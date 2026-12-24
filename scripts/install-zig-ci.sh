#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=ghostty-zig-version.sh
source "$SCRIPT_DIR/ghostty-zig-version.sh"

ZIG_REQUIRED="${ZIG_REQUIRED:-$(ghostty_minimum_zig_version "$REPO_ROOT")}"

# Install only a Zig that the license review recorded: the shipped Zig
# (toolchains.json zig ci_version; the app and the npm/PyPI packages ship its
# LICENSE) or the Zig SDK conformance version (cmux-tui/bindings/zig/build.zig.zon).
python3 -I - "$REPO_ROOT" "$ZIG_REQUIRED" <<'PY'
import json, os, re, sys

root, required = sys.argv[1], sys.argv[2]
with open(os.path.join(root, "cmux-tui/build-support/notices/toolchains/toolchains.json"), encoding="utf-8") as f:
    versions = [zig["ci_version"] for zig in json.load(f)["zig"]]
zon = os.path.join(root, "cmux-tui/bindings/zig/build.zig.zon")
if os.path.isfile(zon):
    with open(zon, encoding="utf-8") as f:
        found = re.search(r'^\s*\.minimum_zig_version\s*=\s*"([^"]+)"', f.read(), re.M)
    if found:
        versions.append(found.group(1))
if required not in versions:
    listed = " ".join(versions) + (" " if versions else "")
    sys.stderr.write(
        f"error: zig {required} is not a reviewed Zig version ({listed}); "
        "record its LICENSE in cmux-tui/build-support/notices/toolchains/toolchains.json (ci_version) first\n"
    )
    sys.exit(1)
PY
# A one-line Zig standard library fix that a reviewed Zig needs, the same one
# ghostty-next's next/install-zig.sh applies (next/toolchain.env): Zig master
# 0bfd34342b ("std.Io.Threaded: only use spawnDarwin in processReplace when
# spawning is supported", not in 0.17.0). Without it no iOS slice of
# libghostty-vt compiles (processReplace reaches getDevNullFd, and iOS's NullFile
# has no fd). The file's sha256 is checked before and after the edit, so a fresh
# or reused install is byte-identical; the file is the same in every 0.17.0
# tarball (macOS and Linux, aarch64 and x86_64).
ZIG_STD_PATCH_FILE=""
ZIG_STD_PATCH_FROM=""
ZIG_STD_PATCH_TO=""
case "$ZIG_REQUIRED" in
  0.17.0)
    ZIG_STD_PATCH_FILE="std/Io/Threaded.zig"
    ZIG_STD_PATCH_FROM="1a770001e309f24c8c58a9fdb3c095994c454cbfa9dba9d4f1dede2f134eeac7"
    ZIG_STD_PATCH_TO="1d7bdb0d31fb82dc47c3b5568691db2ef2f7c8313b6a02a311644f212acb412f"
    ;;
esac

file_sha256() {
  if command -v sha256sum >/dev/null 2>&1; then
    local sum _
    read -r sum _ < <(sha256sum "$1")
    printf '%s\n' "$sum"
  else
    python3 -I -c '
import hashlib, sys
h = hashlib.sha256()
with open(sys.argv[1], "rb") as f:
    for chunk in iter(lambda: f.read(1048576), b""):
        h.update(chunk)
print(h.hexdigest())
' "$1"
  fi
}

copy_cow_file() {
  local src="$1" dst="$2"
  rm -f "$dst"
  /bin/cp -c "$src" "$dst" 2>/dev/null || cp "$src" "$dst"
}

# True when the Zig lib dir carries the reviewed std (patched, when this Zig
# needs the patch).
zig_std_is_reviewed() {
  local lib_dir="$1"
  [ -n "$ZIG_STD_PATCH_FILE" ] || return 0
  [ -f "$lib_dir/$ZIG_STD_PATCH_FILE" ] || return 1
  [ "$(file_sha256 "$lib_dir/$ZIG_STD_PATCH_FILE")" = "$ZIG_STD_PATCH_TO" ]
}

# Apply the std fix to an extracted Zig lib dir (before it is installed).
patch_zig_std() {
  local lib_dir="$1"
  [ -n "$ZIG_STD_PATCH_FILE" ] || return 0
  local file="$lib_dir/$ZIG_STD_PATCH_FILE"
  local sum
  sum="$(file_sha256 "$file")"
  [ "$sum" = "$ZIG_STD_PATCH_TO" ] && return 0
  if [ "$sum" != "$ZIG_STD_PATCH_FROM" ]; then
    echo "error: unexpected ${file} sha256 ${sum} (expected ${ZIG_STD_PATCH_FROM})" >&2
    exit 1
  fi
  # Portable edit (BSD and GNU sed differ on -i).
  sed 's/^    if (is_darwin) if (t.spawnDarwin($/    if (is_darwin and process.can_spawn) if (t.spawnDarwin(/' "$file" > "$file.patched"
  mv "$file.patched" "$file"
  sum="$(file_sha256 "$file")"
  if [ "$sum" != "$ZIG_STD_PATCH_TO" ]; then
    echo "error: the Zig std patch gave ${file} sha256 ${sum} (expected ${ZIG_STD_PATCH_TO})" >&2
    exit 1
  fi
  echo "patched ${file} (Zig 0bfd34342b: no spawnDarwin where spawning is unsupported)"
}

ZIG_MINISIGN_PUBLIC_KEY="${ZIG_MINISIGN_PUBLIC_KEY:-RWSGOq2NVecA2UPNdBUZykf1CCb147pkmdtYxgb3Ti+JO/wCYvhbAb/U}"
ZIG_INDEX_URL="${ZIG_INDEX_URL:-https://ziglang.org/download/index.json}"
ZIG_EXPECTED_SHA256="${ZIG_EXPECTED_SHA256:-}"
ZIG_WORK_PARENT="${RUNNER_TEMP:-/tmp/cmux-zig-ci}"
ZIG_SYSTEM_PREFIX="${ZIG_SYSTEM_PREFIX:-/usr/local}"
ZIG_SYSTEM_PREFIX="${ZIG_SYSTEM_PREFIX%/}"
ZIG_DOWNLOAD_ATTEMPTS="${ZIG_DOWNLOAD_ATTEMPTS:-2}"
ZIG_DOWNLOAD_RETRY_DELAY="${ZIG_DOWNLOAD_RETRY_DELAY:-10}"
# Keep the default short enough for the standard hosted macOS job even when a job
# invokes this installer twice. Dedicated release jobs can set a larger value,
# up to ZIG_DOWNLOAD_BUDGET_MAX_SECONDS, when their job timeout allows it.
ZIG_DOWNLOAD_BUDGET_SECONDS="${ZIG_DOWNLOAD_BUDGET_SECONDS:-480}"
ZIG_DOWNLOAD_BUDGET_MAX_SECONDS=3600
ZIG_DOWNLOAD_ATTEMPTS_MAX=8
ZIG_DOWNLOAD_RETRY_DELAY_MAX_SECONDS=60
export HOMEBREW_NO_AUTO_UPDATE="${HOMEBREW_NO_AUTO_UPDATE:-1}"
export HOMEBREW_NO_INSTALL_CLEANUP="${HOMEBREW_NO_INSTALL_CLEANUP:-1}"
export HOMEBREW_NO_ENV_HINTS="${HOMEBREW_NO_ENV_HINTS:-1}"

normalize_bounded_integer() {
  local name="$1"
  local raw="$2"
  local minimum="$3"
  local maximum="$4"
  local normalized

  case "$raw" in
    ''|*[!0-9]*)
      echo "Invalid ${name}: ${raw}" >&2
      return 1
      ;;
  esac

  # Strip leading zeroes before comparing. This avoids overflowing Bash's
  # integer parser when an untrusted value contains many digits.
  normalized="${raw#"${raw%%[!0]*}"}"
  [ -n "$normalized" ] || normalized=0
  if [ "${#normalized}" -gt "${#maximum}" ] || {
    [ "${#normalized}" -eq "${#maximum}" ] && [ "$normalized" -gt "$maximum" ]
  }; then
    echo "${name}=${raw} exceeds maximum ${maximum}; using ${maximum}" >&2
    normalized="$maximum"
  fi
  if [ "$normalized" -lt "$minimum" ]; then
    echo "${name} must be at least ${minimum}: ${raw}" >&2
    return 1
  fi
  printf '%s\n' "$normalized"
}

ZIG_DOWNLOAD_ATTEMPTS="$(normalize_bounded_integer \
  ZIG_DOWNLOAD_ATTEMPTS "$ZIG_DOWNLOAD_ATTEMPTS" 1 "$ZIG_DOWNLOAD_ATTEMPTS_MAX")"
ZIG_DOWNLOAD_RETRY_DELAY="$(normalize_bounded_integer \
  ZIG_DOWNLOAD_RETRY_DELAY "$ZIG_DOWNLOAD_RETRY_DELAY" 0 "$ZIG_DOWNLOAD_RETRY_DELAY_MAX_SECONDS")"
ZIG_DOWNLOAD_BUDGET_SECONDS="$(normalize_bounded_integer \
  ZIG_DOWNLOAD_BUDGET_SECONDS "$ZIG_DOWNLOAD_BUDGET_SECONDS" 1 "$ZIG_DOWNLOAD_BUDGET_MAX_SECONDS")"

# ZIG_PUBLISH_ENV names the variable later steps read the Zig path from
# (default CMUX_ZIG, which also puts the Zig first on PATH). Another name
# publishes only that variable and leaves PATH and CMUX_ZIG alone, so a job
# that builds both Ghostty trees keeps a second Zig beside its default one
# (with ZIG_FORCE_LOCAL_INSTALL=1, so the system zig is not replaced).
ZIG_PUBLISH_ENV="${ZIG_PUBLISH_ENV:-CMUX_ZIG}"
case "$ZIG_PUBLISH_ENV" in
  *[!A-Za-z0-9_]* | [0-9]*)
    echo "Invalid ZIG_PUBLISH_ENV: ${ZIG_PUBLISH_ENV}" >&2
    exit 1
    ;;
esac
if [ "$ZIG_PUBLISH_ENV" != CMUX_ZIG ] && [ "${ZIG_FORCE_LOCAL_INSTALL:-0}" != "1" ]; then
  echo "ZIG_PUBLISH_ENV=${ZIG_PUBLISH_ENV} needs ZIG_FORCE_LOCAL_INSTALL=1 (a system install would replace the default zig)" >&2
  exit 1
fi

publish_zig_for_later_steps() {
  local zig_path="$1"
  local zig_parent="${zig_path%/*}"
  [ "$zig_parent" != "$zig_path" ] || zig_parent="."
  local zig_dir
  zig_dir="$(cd "$zig_parent" && pwd)"
  zig_path="${zig_dir}/${zig_path##*/}"
  if [ -n "${GITHUB_PATH:-}" ] && [ "$ZIG_PUBLISH_ENV" = CMUX_ZIG ]; then
    echo "$zig_dir" >> "$GITHUB_PATH"
  fi
  if [ -n "${GITHUB_ENV:-}" ]; then
    echo "${ZIG_PUBLISH_ENV}=$zig_path" >> "$GITHUB_ENV"
  fi
}

zig_has_required_version() {
  local zig_path="$1"
  [ -x "$zig_path" ] || return 1
  [ "$("$zig_path" version 2>/dev/null || true)" = "$ZIG_REQUIRED" ] || return 1
  # Parse `zig env`, confirm std/std.zig exists, and verify the reviewed std
  # patch SHA-256 in a single Python process (no separate sha256 fork).
  local check_rc=0
  "$zig_path" env 2>/dev/null | python3 -I -c '
import hashlib, json, os, re, sys

patch_file, patch_to = sys.argv[1], sys.argv[2]
text = sys.stdin.read()
try:
    lib_dir = json.loads(text).get("lib_dir", "")
except Exception:
    match = re.search(r"(?m)^\s*\.lib_dir\s*=\s*\"([^\"]*)\"", text)
    lib_dir = match.group(1) if match else ""
if not lib_dir or not os.path.isfile(os.path.join(lib_dir, "std", "std.zig")):
    sys.exit(1)
if patch_file:
    target = os.path.join(lib_dir, patch_file)
    if not os.path.isfile(target):
        sys.exit(2)
    h = hashlib.sha256()
    with open(target, "rb") as f:
        for chunk in iter(lambda: f.read(1048576), b""):
            h.update(chunk)
    if h.hexdigest() != patch_to:
        sys.exit(2)
' "$ZIG_STD_PATCH_FILE" "$ZIG_STD_PATCH_TO" || check_rc=$?
  if [ "$check_rc" -eq 2 ]; then
    echo "zig ${ZIG_REQUIRED} at ${zig_path} lacks the reviewed ${ZIG_STD_PATCH_FILE}; installing a patched copy" >&2
    return 1
  fi
  [ "$check_rc" -eq 0 ]
}

use_existing_zig_if_available() {
  if [ "${ZIG_FORCE_LOCAL_INSTALL:-0}" = "1" ]; then
    return 0
  fi

  local candidate
  local seen=" "
  # ZIG_REUSE_CANDIDATES: the fixed places checked after PATH (tests set it empty, so a Zig a reused runner keeps
  # in /usr/local/bin cannot answer for the fixture's).
  local fixed="${ZIG_REUSE_CANDIDATES-/opt/homebrew/bin/zig /usr/local/bin/zig}"
  # shellcheck disable=SC2086 # word-split on purpose: a space-separated list of paths
  for candidate in "$(command -v zig 2>/dev/null || true)" $fixed; do
    [ -n "$candidate" ] || continue
    [ -x "$candidate" ] || continue
    _cand_dir="${candidate%/*}"
    [ "$_cand_dir" != "$candidate" ] || _cand_dir="."
    candidate="$(cd "$_cand_dir" && pwd)/${candidate##*/}"
    case "$seen" in
      *" $candidate "*) continue ;;
    esac
    seen="${seen}${candidate} "
    if zig_has_required_version "$candidate"; then
      echo "zig ${ZIG_REQUIRED} already installed at $candidate"
      publish_zig_for_later_steps "$candidate"
      exit 0
    fi
  done
}

use_existing_zig_if_available

case "$(uname -s)" in
  Darwin)
    ZIG_OS="macos"
    ZIG_UNSUPPORTED_OS="macOS"
    ;;
  Linux)
    ZIG_OS="linux"
    ZIG_UNSUPPORTED_OS="Linux"
    ;;
  *)
    echo "Unsupported operating system: $(uname -s)" >&2
    exit 1
    ;;
esac

case "$(uname -m)" in
  arm64 | aarch64) ZIG_ARCH="aarch64" ;;
  x86_64) ZIG_ARCH="x86_64" ;;
  *)
    echo "Unsupported ${ZIG_UNSUPPORTED_OS} architecture: $(uname -m)" >&2
    exit 1
    ;;
esac

ZIG_NAME="zig-${ZIG_ARCH}-${ZIG_OS}-${ZIG_REQUIRED}"

# ZIG_KEEP_DIR: a directory on this runner that keeps the verified, patched Zig
# install between jobs, at the version-pinned path ZIG_KEEP_DIR/ZIG_NAME. A kept
# install answers at once (no download, no extraction), even with
# ZIG_FORCE_LOCAL_INSTALL=1: it is never the system zig, and its marker names the
# pinned tarball SHA-256 (scripts/ci/zig-tarballs.sha256) it came from. The first
# job on a runner that lacks it installs there, so every later job reuses it.
# Why: nightly-next-one downloaded ghostty-next's Zig 0.17.0 on every cold job
# (2.6 min in run 45562645699; 21 min in run 45581454962 when two mirrors failed).
ZIG_KEEP_DIR="${ZIG_KEEP_DIR:-}"
ZIG_KEEP_DIR="${ZIG_KEEP_DIR%/}"
ZIG_KEEP_MARKER=".cmux-zig-tarball-sha256"

pinned_zig_file_sha256() {
  local pin_file="$REPO_ROOT/scripts/ci/zig-tarballs.sha256"
  [ -r "$pin_file" ] || return 0
  local target="${ZIG_NAME}.tar.xz" sha name _rest
  while read -r sha name _rest; do
    case "$sha" in
      ''|'#'*) continue ;;
    esac
    if [ "$name" = "$target" ]; then
      printf '%s\n' "$sha"
      return 0
    fi
  done < "$pin_file"
}

pinned_zig_sha256() {
  if [ -n "$ZIG_EXPECTED_SHA256" ]; then
    printf '%s\n' "$ZIG_EXPECTED_SHA256"
    return 0
  fi
  pinned_zig_file_sha256
}

kept_zig_is_valid() {
  local root="$1"
  local pinned
  pinned="$(pinned_zig_sha256)"
  [ -n "$pinned" ] || return 1
  [ -f "$root/$ZIG_KEEP_MARKER" ] || return 1
  [ "$(<"$root/$ZIG_KEEP_MARKER")" = "$pinned" ] || return 1
  [ -f "$root/lib/std/std.zig" ] || return 1
  zig_std_is_reviewed "$root/lib" || return 1
  [ -x "$root/zig" ] || return 1
  [ "$("$root/zig" version 2>/dev/null || true)" = "$ZIG_REQUIRED" ]
}

if [ -n "$ZIG_KEEP_DIR" ] && kept_zig_is_valid "$ZIG_KEEP_DIR/$ZIG_NAME"; then
  echo "zig ${ZIG_REQUIRED} already kept at ${ZIG_KEEP_DIR}/${ZIG_NAME}"
  publish_zig_for_later_steps "${ZIG_KEEP_DIR}/${ZIG_NAME}/zig"
  exit 0
fi

mkdir -p "$ZIG_WORK_PARENT"
ZIG_WORK_ROOT="$(mktemp -d "${ZIG_WORK_PARENT%/}/cmux-zig-install-${ZIG_REQUIRED}.XXXXXX")"
cleanup_work_root() {
  rm -rf "$ZIG_WORK_ROOT"
}
trap cleanup_work_root EXIT
ZIG_TAR="${ZIG_WORK_ROOT}/${ZIG_NAME}.tar.xz"
ZIG_SIG="${ZIG_TAR}.minisig"
ZIG_DIR="${ZIG_WORK_ROOT}/${ZIG_NAME}"
ZIG_OFFICIAL_URL="${ZIG_OFFICIAL_URL:-https://ziglang.org/download/${ZIG_REQUIRED}/${ZIG_NAME}.tar.xz}"
# The Tsimnet mirror is the reliable first hop for CI. Keep the previous
# mirrors as configurable secondary/tertiary fallbacks before the official
# endpoint.
ZIG_MIRROR_URL="${ZIG_MIRROR_URL:-https://zig-mirror.tsimnet.eu/zig/${ZIG_NAME}.tar.xz}"
ZIG_SECONDARY_MIRROR_URL="${ZIG_SECONDARY_MIRROR_URL:-https://zigmirror.hryx.net/zig/${ZIG_NAME}.tar.xz}"
ZIG_TERTIARY_MIRROR_URL="${ZIG_TERTIARY_MIRROR_URL:-https://pkg.hexops.org/zig/${ZIG_NAME}.tar.xz}"
ZIG_INDEX_ARCH="${ZIG_ARCH}-${ZIG_OS}"
ZIG_DOWNLOAD_DEADLINE_SECONDS=0
# The deadline of the source being tried (download_zig_artifact). Each later
# source keeps ZIG_SOURCE_RESERVE_SECONDS of the budget, so one stalled mirror
# cannot use the whole budget and starve the official URL
# (FLAKE-ZIG-MIRRORS-502). The reserve applies when the budget holds it for
# every fallback; a small budget keeps the plain overall deadline.
ZIG_SOURCE_DEADLINE_SECONDS=0
ZIG_SOURCE_RESERVE_SECONDS="${ZIG_SOURCE_RESERVE_SECONDS:-90}"
# A directory that keeps verified tarballs between jobs (an actions/cache path
# or a reused runner's cache). A cached tarball is used only when it matches
# the expected SHA-256; any other file there is deleted.
ZIG_TARBALL_CACHE_DIR="${ZIG_TARBALL_CACHE_DIR:-}"
# The build-fleet worker on every owned Mac keeps a tree of each Zig pin in use,
# <fleet>/tools/zig-<version> (cmuxterm-hq build-fleet/cmd/worker
# toolchain_provision.go: the ziglang.org tarball, its sha256 checked against
# the download index, unpacked as is). A job that finds the tree of
# ZIG_REQUIRED takes it instead of downloading: the nightly spent 2.6 minutes
# installing Zig. A Zig that needs the std fix gets a clone of the tree (APFS
# clonefile, no bytes copied) that the fix is applied to; the fleet's tree is
# never edited. An empty ZIG_FLEET_TOOLS_DIR turns this off (tests).
ZIG_FLEET_TOOLS_DIR="${ZIG_FLEET_TOOLS_DIR-${CMUX_FLEET_DIR:-/Users/Shared/cmux-build-fleet}/tools}"
ZIG_FROM_FLEET_TREE=0
# The unpacked, std-fixed Zig tree, kept in the CI cache bucket (scripts/ci/r2-cache.sh, a tar.zst) under
# zig_tree_key: the tarball's pinned SHA-256 and the fixed std file's SHA-256. A runner with no Zig restores
# it instead of downloading and unpacking the .tar.xz. Why: on 2026-11-25 the fast tier (cargo) job of
# cmux#55016 (Freestyle runner fsr-1795642087-817423) spent 37 min in this script: 90 s downloading, 31 min
# in `tar xf` of the xz tarball and 5 min in `sudo cp -R` of the tree, and its 30-min job timeout cancelled
# it; a healthy Freestyle runner takes 14 s. zig-tarball-r2.sh seed saves the tree from feat-cmux-next. A
# restored tree is used only when its zig reports ZIG_REQUIRED and its std is the reviewed one
# (zig_std_is_reviewed); anything else is a miss and the verified download runs. ZIG_TREE_R2_URL is the
# bucket's public URL (default https://ci-cache-next.cmux.com under GitHub Actions; empty turns it off).
if [ -z "${ZIG_TREE_R2_URL+set}" ] && [ "${GITHUB_ACTIONS:-}" = true ]; then
  ZIG_TREE_R2_URL=https://ci-cache-next.cmux.com
fi
ZIG_TREE_R2_URL="${ZIG_TREE_R2_URL:-}"
ZIG_TREE_NAMESPACE="${RUNNER_OS:-$(uname -s)}-${RUNNER_ARCH:-$(uname -m)}"

# The cache key of the patched tree; fails when the tarball has no pinned SHA-256.
zig_tree_key() {
  local pinned patch_tag="${ZIG_STD_PATCH_TO:-unpatched}"
  pinned="$(pinned_zig_file_sha256)"
  [ -n "$pinned" ] || return 1
  printf 'zig-tree-v1-%s-%s-%s\n' "$ZIG_NAME" "${pinned:0:16}" "${patch_tag:0:16}"
}

if [ "${ZIG_PRINT_TREE_KEY:-0}" = 1 ]; then
  zig_tree_key
  exit 0
fi

# Restore the patched tree from the bucket into ZIG_DIR. Returns 1, saying why, on any miss.
restore_zig_tree_from_bucket() {
  [ -n "$ZIG_TREE_R2_URL" ] || return 1
  [ -f "$SCRIPT_DIR/ci/r2-cache.sh" ] || return 1
  local key
  key="$(zig_tree_key)" || return 1
  local dest="${ZIG_WORK_ROOT}/tree-cache"
  local started="$SECONDS"
  CI_CACHE_R2_PUBLIC_URL="$ZIG_TREE_R2_URL" CI_CACHE_R2_NAMESPACE="$ZIG_TREE_NAMESPACE" GITHUB_OUTPUT='' \
    bash "$SCRIPT_DIR/ci/r2-cache.sh" restore "$dest" "$key" >/dev/null 2>&1 || true
  local tree="$dest/$ZIG_NAME"
  if [ ! -x "$tree/zig" ]; then
    echo "no cached zig tree ${key}; downloading the tarball" >&2
    rm -rf "$dest"
    return 1
  fi
  if [ "$("$tree/zig" version 2>/dev/null || true)" != "$ZIG_REQUIRED" ] || [ ! -f "$tree/lib/std/std.zig" ] \
      || ! zig_std_is_reviewed "$tree/lib"; then
    echo "the cached zig tree ${key} is not a reviewed zig ${ZIG_REQUIRED}; downloading the tarball" >&2
    rm -rf "$dest"
    return 1
  fi
  rm -rf "$ZIG_DIR"
  mv "$tree" "$ZIG_DIR"
  rm -rf "$dest"
  echo "zig ${ZIG_REQUIRED}: restored the patched tree ${key} from the CI cache in $((SECONDS - started)) s (no download, no unpack of the .tar.xz)"
}

# Use the fleet's prebaked tree of ZIG_REQUIRED when there is one. Publishes it
# and exits when its std is already the reviewed one; else clones it to
# ZIG_DIR (ZIG_FROM_FLEET_TREE=1) for the std fix and install below. Returns 1,
# saying why, when there is no usable tree (the caller downloads).
use_fleet_zig_tree() {
  [ -n "$ZIG_FLEET_TOOLS_DIR" ] || return 1
  local tree="${ZIG_FLEET_TOOLS_DIR%/}/zig-${ZIG_REQUIRED}"
  if [ ! -x "$tree/zig" ]; then
    if [ -d "$ZIG_FLEET_TOOLS_DIR" ]; then
      echo "no fleet-prebaked zig ${ZIG_REQUIRED} at ${tree}; downloading it" >&2
    fi
    return 1
  fi
  if [ "$("$tree/zig" version 2>/dev/null || true)" != "$ZIG_REQUIRED" ] || [ ! -f "$tree/lib/std/std.zig" ]; then
    echo "the fleet zig tree ${tree} is not a complete zig ${ZIG_REQUIRED}; downloading it" >&2
    return 1
  fi
  if zig_std_is_reviewed "$tree/lib"; then
    echo "zig ${ZIG_REQUIRED}: using the fleet-prebaked tree ${tree} (no download)"
    publish_zig_for_later_steps "$tree/zig"
    exit 0
  fi
  rm -rf "$ZIG_DIR"
  # -c: clonefile on APFS (macOS cp); anything else copies.
  if ! cp -cR "$tree" "$ZIG_DIR" 2>/dev/null; then
    rm -rf "$ZIG_DIR"
    if ! cp -R "$tree" "$ZIG_DIR"; then
      rm -rf "$ZIG_DIR"
      echo "could not copy the fleet zig tree ${tree}; downloading it" >&2
      return 1
    fi
  fi
  echo "zig ${ZIG_REQUIRED}: cloned the fleet-prebaked tree ${tree} for the std fix (no download)"
  ZIG_FROM_FLEET_TREE=1
}

download_now_seconds() {
  # Tests may provide a monotonic clock file so retry/deadline behavior can be
  # exercised without waiting on wall-clock time. Production uses Bash's
  # monotonic SECONDS counter.
  if [ -n "${ZIG_DOWNLOAD_TEST_CLOCK_FILE:-}" ]; then
    printf '%s\n' "$(<"$ZIG_DOWNLOAD_TEST_CLOCK_FILE")"
  else
    printf '%s\n' "$SECONDS"
  fi
}

download_seconds_remaining() {
  local now
  now="$(download_now_seconds)"
  case "$now" in
    ''|*[!0-9]*)
      echo "Invalid download clock value: ${now}" >&2
      return 1
      ;;
  esac
  local deadline="$ZIG_DOWNLOAD_DEADLINE_SECONDS"
  if [ "$ZIG_SOURCE_DEADLINE_SECONDS" -gt 0 ] && [ "$ZIG_SOURCE_DEADLINE_SECONDS" -lt "$deadline" ]; then
    deadline="$ZIG_SOURCE_DEADLINE_SECONDS"
  fi
  local remaining=$((deadline - now))
  if [ "$remaining" -le 0 ]; then
    if [ "$deadline" -lt "$ZIG_DOWNLOAD_DEADLINE_SECONDS" ]; then
      echo "Zig download source share used up; later sources keep their reserve" >&2
    else
      echo "Zig download deadline exceeded (${ZIG_DOWNLOAD_BUDGET_SECONDS}s budget)" >&2
    fi
    return 1
  fi
  printf '%s\n' "$remaining"
}

download_sleep() {
  local delay="$1"
  if [ -n "${ZIG_DOWNLOAD_TEST_CLOCK_FILE:-}" ]; then
    local now
    now="$(download_now_seconds)"
    printf '%s\n' "$((now + delay))" > "$ZIG_DOWNLOAD_TEST_CLOCK_FILE"
  else
    sleep "$delay"  # sleep-ok: retry backoff delay (the test clock stands in for it)
  fi
}

download_file() {
  local url="$1"
  local output="$2"
  local partial_output="${3:-${output}.part}"
  local attempt=1
  local curl_status=1
  local remaining
  local attempt_timeout
  local connect_timeout

  # Keep retries outside curl. Each curl process receives a timeout no larger
  # than the remaining invocation budget, while the mirror-specific partial
  # file carries progress into the next process.
  while [ "$attempt" -le "$ZIG_DOWNLOAD_ATTEMPTS" ]; do
    if ! remaining="$(download_seconds_remaining)"; then
      return "$curl_status"
    fi
    attempt_timeout="$remaining"
    if [ "$attempt_timeout" -gt 300 ]; then
      attempt_timeout=300
    fi
    connect_timeout=20
    if [ "$connect_timeout" -gt "$attempt_timeout" ]; then
      connect_timeout="$attempt_timeout"
    fi
    if curl \
        --fail \
        --location \
        --show-error \
        --continue-at - \
        --connect-timeout "$connect_timeout" \
        --max-time "$attempt_timeout" \
        "$url" \
        --output "$partial_output"; then
      if ! mv -f "$partial_output" "$output"; then
        return 1
      fi
      return 0
    else
      curl_status="$?"
    fi

    # A server that cannot honor Range cannot resume this partial file. Curl
    # reports that condition as CURLE_RANGE_ERROR (33); only then is it safe
    # to discard the bytes and restart from zero. Preserve partial bytes for
    # every other failure so the next attempt resumes this same mirror.
    if [ "$curl_status" -eq 33 ]; then
      rm -f "$partial_output"
    fi
    if [ "$attempt" -lt "$ZIG_DOWNLOAD_ATTEMPTS" ] && [ "$ZIG_DOWNLOAD_RETRY_DELAY" -gt 0 ]; then
      if ! remaining="$(download_seconds_remaining)"; then
        return "$curl_status"
      fi
      if [ "$remaining" -le "$ZIG_DOWNLOAD_RETRY_DELAY" ]; then
        echo "Zig download deadline leaves no time for another retry" >&2
        return "$curl_status"
      fi
      download_sleep "$ZIG_DOWNLOAD_RETRY_DELAY"
    fi
    attempt=$((attempt + 1))
  done
  return "$curl_status"
}

download_zig_artifact() {
  local suffix="$1"
  local output="$2"
  local mirror_name
  local mirror_url
  local partial_output

  # Each mirror gets its own resumable file. A failed transfer can therefore
  # resume from the same mirror, while a fallback starts with that mirror's
  # own bytes instead of appending to a partial response from another source.
  rm -f "$output"
  local sources_after=3
  local reserve=0
  if [ $((ZIG_SOURCE_RESERVE_SECONDS * 4)) -le "$ZIG_DOWNLOAD_BUDGET_SECONDS" ]; then
    reserve="$ZIG_SOURCE_RESERVE_SECONDS"
  fi
  for mirror_name in primary secondary tertiary official; do
    ZIG_SOURCE_DEADLINE_SECONDS=$((ZIG_DOWNLOAD_DEADLINE_SECONDS - reserve * sources_after))
    sources_after=$((sources_after - 1))
    case "$mirror_name" in
      primary) mirror_url="$ZIG_MIRROR_URL" ;;
      secondary) mirror_url="$ZIG_SECONDARY_MIRROR_URL" ;;
      tertiary) mirror_url="$ZIG_TERTIARY_MIRROR_URL" ;;
      official) mirror_url="$ZIG_OFFICIAL_URL" ;;
    esac
    partial_output="${output}.${mirror_name}.part"
    if download_file "${mirror_url}${suffix}" "$output" "$partial_output"; then
      return 0
    fi
    case "$mirror_name" in
      primary)
        echo "Primary mirror download failed; retrying from ${ZIG_SECONDARY_MIRROR_URL}${suffix}" >&2
        ;;
      secondary)
        echo "Secondary mirror download failed; retrying from ${ZIG_TERTIARY_MIRROR_URL}${suffix}" >&2
        ;;
      tertiary)
        echo "Tertiary mirror download failed; retrying from ${ZIG_OFFICIAL_URL}${suffix}" >&2
        ;;
      official)
        echo "Official Zig download failed: ${mirror_url}${suffix}" >&2
        ;;
    esac
  done
  ZIG_SOURCE_DEADLINE_SECONDS=0
  return 1
}

resolve_zig_sha256() {
  if [ -n "$ZIG_EXPECTED_SHA256" ]; then
    printf '%s\n' "$ZIG_EXPECTED_SHA256"
    return 0
  fi
  # The repository pins the CI tarballs' SHA-256 (no index download needed).
  local pinned
  pinned="$(pinned_zig_file_sha256)"
  if [ -n "$pinned" ]; then
    printf '%s\n' "$pinned"
    return 0
  fi

  local index_file="${ZIG_WORK_ROOT}/zig-download-index-${ZIG_REQUIRED}.json"
  download_file "$ZIG_INDEX_URL" "$index_file" "${index_file}.part"
  python3 - "$index_file" "$ZIG_REQUIRED" "$ZIG_INDEX_ARCH" <<'PY'
import json
import sys

index_path, version, arch = sys.argv[1:4]
with open(index_path, "r", encoding="utf-8") as handle:
    data = json.load(handle)

try:
    shasum = data[version][arch]["shasum"]
except KeyError as exc:
    raise SystemExit(f"missing Zig checksum for {version} {arch}: {exc}") from exc

if not isinstance(shasum, str) or not shasum:
    raise SystemExit(f"invalid Zig checksum for {version} {arch}")

print(shasum)
PY
  rm -f "$index_file"
}

verify_zig_sha256() {
  local expected_sha256="$1" actual_sha256
  actual_sha256="$(file_sha256 "$ZIG_TAR")"
  if [ "$actual_sha256" = "$expected_sha256" ]; then
    printf '%s: OK\n' "$ZIG_TAR"
    return 0
  fi
  printf '%s: FAILED\n' "$ZIG_TAR" >&2
  return 1
}

# Move the verified, patched tree to ZIG_KEEP_DIR/ZIG_NAME and publish it. A
# kept copy that turned valid meanwhile (a concurrent job on this runner) wins
# and ours is dropped; a broken one is replaced. Any failure returns 1 and the
# caller installs job-locally as before.
install_zig_kept() {
  local target="${ZIG_KEEP_DIR}/${ZIG_NAME}"
  local staged="${ZIG_KEEP_DIR}/.${ZIG_NAME}.$$"
  mkdir -p "$ZIG_KEEP_DIR" 2>/dev/null || return 1
  rm -rf "$staged"
  pinned_zig_sha256 > "$ZIG_DIR/$ZIG_KEEP_MARKER" || return 1
  mv "$ZIG_DIR" "$staged" || { rm -rf "$staged"; return 1; }
  if kept_zig_is_valid "$target"; then
    rm -rf "$staged"
    echo "zig ${ZIG_REQUIRED} was kept at ${target} by another job meanwhile"
  else
    rm -rf "$target"
    # On any miss, hand the tree back to the caller's job-local install.
    if ! mv "$staged" "$target" 2>/dev/null; then
      mv "$staged" "$ZIG_DIR"
      return 1
    fi
    if ! kept_zig_is_valid "$target"; then
      mv "$target" "$ZIG_DIR"
      return 1
    fi
    echo "kept zig ${ZIG_REQUIRED} at ${target} for later jobs on this runner"
  fi
  publish_zig_for_later_steps "${target}/zig"
  "${target}/zig" version
}

install_zig_without_sudo() {
  if [ -n "$ZIG_KEEP_DIR" ] && [ -z "${ZIG_INSTALL_ROOT:-}" ] && [ -n "$(pinned_zig_sha256)" ]; then
    install_zig_kept && return 0
    echo "could not keep zig ${ZIG_REQUIRED} under ${ZIG_KEEP_DIR}; installing it job-locally" >&2
  fi
  local install_parent="${RUNNER_TEMP:-/tmp/cmux-zig-ci}"
  local install_root="${ZIG_INSTALL_ROOT:-${install_parent}}"
  local source_root
  local target_root
  if [ "$(basename "$install_root")" != "$ZIG_NAME" ]; then
    install_root="${install_root%/}/${ZIG_NAME}"
  fi
  source_root="$(cd "$ZIG_DIR" && pwd -P)"
  mkdir -p "$(dirname "$install_root")"
  target_root="$(cd "$(dirname "$install_root")" && pwd -P)/$(basename "$install_root")"
  if [ "$(basename "$target_root")" != "$ZIG_NAME" ]; then
    echo "Refusing unsafe Zig install root: ${target_root}" >&2
    exit 1
  fi
  if [ "${ZIG_FORCE_LOCAL_INSTALL:-0}" = "1" ]; then
    echo "ZIG_FORCE_LOCAL_INSTALL=1; installing zig under ${target_root}"
  else
    echo "sudo unavailable; installing zig under ${target_root}"
  fi
  if [ "$source_root" != "$target_root" ]; then
    rm -rf "$target_root"
    mv "$source_root" "$target_root"
  fi
  publish_zig_for_later_steps "${target_root}/zig"
  "${target_root}/zig" version
}

# Whether ROOT is a complete, reviewed install of ZIG_REQUIRED (the zig binary, its std, the std fix).
zig_tree_is_complete() {
  local root="$1"
  [ -x "$root/zig" ] && [ -f "$root/lib/std/std.zig" ] && zig_std_is_reviewed "$root/lib" &&
    [ "$("$root/zig" version 2>/dev/null || true)" = "$ZIG_REQUIRED" ]
}

# What is missing from ROOT, for the failure message.
zig_tree_missing() {
  local root="$1"
  if [ ! -x "$root/zig" ]; then echo "no executable ${root}/zig"
  elif [ ! -f "$root/lib/std/std.zig" ]; then echo "no ${root}/lib/std/std.zig"
  elif ! zig_std_is_reviewed "$root/lib"; then echo "${root}/lib/${ZIG_STD_PATCH_FILE} is not the reviewed one"
  else echo "${root}/zig version is '$("$root/zig" version 2>/dev/null || true)', not ${ZIG_REQUIRED}"
  fi
}

# Rename SRC to DEST only when DEST does not exist (os.rename onto a non-empty directory fails on Linux and
# macOS alike), so two jobs never nest one tree inside the other the way `mv SRC DEST` does when DEST is a dir.
sudo_rename_into_place() {
  sudo -n python3 -c 'import os, sys; os.rename(sys.argv[1], sys.argv[2])' "$1" "$2" 2>/dev/null
}

# Rebuilds ZIG_DIR from the CI cache or the verified tarball. A failed system
# install moved ZIG_DIR away, so the job-local fallback starts from a fresh,
# checked tree rather than exiting.
refetch_zig_tree() {
  rm -rf "$ZIG_DIR"
  if ! restore_zig_tree_from_bucket; then
    install_downloaded_zig_tree
  fi
  patch_zig_std "$ZIG_DIR/lib"
}

install_zig_with_sudo() {
  local system_prefix="$ZIG_SYSTEM_PREFIX"
  local bin_dir="${system_prefix}/bin"
  local lib_dir="${system_prefix}/lib"
  local install_root="${lib_dir}/${ZIG_NAME}"
  if [ -z "$system_prefix" ] || [ "$system_prefix" = "/" ]; then
    echo "Refusing unsafe Zig system prefix: ${ZIG_SYSTEM_PREFIX}" >&2
    exit 1
  fi
  case "$system_prefix" in
    /*) ;;
    *)
      echo "Refusing non-absolute Zig system prefix: ${system_prefix}" >&2
      exit 1
      ;;
  esac
  sudo -n mkdir -p "$bin_dir" "$lib_dir"
  # Runner slots that share one host (cmux-runner-pool-w1a-0003-2 beside -0003) install this same
  # content-addressed tree at the same time. The old install removed INSTALL_ROOT and moved its own copy in, so
  # one slot's `rm -rf` ran between another's move and its check: "Installed zig 0.17.0 at /usr/local/bin/zig,
  # but its lib_dir is incomplete" (cmux#79814 job 149693102096, cmux#74719 job 149698341474, 2026-12-11).
  # Now a complete tree already there is used as it is; else this job stages its copy beside it and renames it
  # in only when nothing is there, and a broken tree is renamed aside, never removed under a running job.
  if zig_tree_is_complete "$install_root"; then
    echo "zig ${ZIG_REQUIRED} is already installed at ${install_root}; using it"
  else
    local staged="${install_root}.staging.$$"
    # ZIG_DIR is this run's own scratch copy: move it (a rename on one filesystem) rather than copy it file by
    # file (`sudo cp -R` took 5 min on a slow Freestyle disk, 2026-11-25), then make it root's as a copy was.
    # (STAGED is this job's own pid-named path: nothing to clear before the copy.)
    sudo -n mv "$ZIG_DIR" "$staged" || sudo -n cp -R "$ZIG_DIR" "$staged"
    # Root's (0:0 on Linux and macOS), as `sudo cp -R` left it. Every call takes -n: one that
    # would ask a password fails at once rather than waiting on a terminal the job has not got.
    sudo -n chown -R 0:0 "$staged"
    # Every runner user on this host reads the shared tree (slots may run as different users).
    sudo -n chmod -R a+rX "$staged"
    if [ -e "$install_root" ] && ! zig_tree_is_complete "$install_root"; then
      local aside="${install_root}.broken.$$"
      if sudo_rename_into_place "$install_root" "$aside"; then
        sudo -n rm -rf "$aside"
      fi
    fi
    if ! sudo_rename_into_place "$staged" "$install_root"; then
      # Another slot renamed its tree in first; it is the same content-addressed tree.
      echo "zig ${ZIG_REQUIRED}: another job installed ${install_root} first; using it"
    fi
    sudo -n rm -rf "$staged"
  fi
  # Always a symlink this script made: replaced in one step (-n: never followed into the old tree).
  sudo -n ln -sfn "${install_root}/lib" "${lib_dir}/zig"
  # Zig 0.16 on Linux can derive lib_dir from the invoked /usr/local/bin/zig
  # symlink instead of the target executable. A wrapper pins the library root
  # explicitly while keeping the content-addressed install under /usr/local/lib.
  local wrapper="${ZIG_WORK_ROOT}/zig-wrapper"
  printf '%s\n' '#!/bin/bash' \
    "export ZIG_LIB_DIR=$(printf '%q' "${install_root}/lib")" \
    "exec $(printf '%q' "${install_root}/zig") \"\$@\"" > "$wrapper"
  # Written beside the wrapper and renamed over it, so a concurrent job never runs a half-written one.
  sudo -n cp "$wrapper" "${bin_dir}/.zig.$$"
  sudo -n chmod 0755 "${bin_dir}/.zig.$$"
  sudo -n mv -f "${bin_dir}/.zig.$$" "${bin_dir}/zig"
  # Zig 0.16's `zig env` may report a stale lib_dir when installed behind a
  # system wrapper. Verify the version and extracted root directly; the
  # wrapper still exports ZIG_LIB_DIR for compiler invocations.
  if [ "$("${bin_dir}/zig" version 2>/dev/null || true)" != "$ZIG_REQUIRED" ] ||
     ! zig_tree_is_complete "$install_root"; then
    echo "Installed zig ${ZIG_REQUIRED} at ${bin_dir}/zig, but its lib_dir is incomplete: $(zig_tree_missing "$install_root")" >&2
    return 1
  fi
  publish_zig_for_later_steps "${bin_dir}/zig"
  "${bin_dir}/zig" version
}

# Download, verify and unpack the Zig tarball into ZIG_DIR.
install_downloaded_zig_tree() {
  echo "Installing verified zig ${ZIG_REQUIRED}"
  rm -f "$ZIG_TAR" "$ZIG_SIG"
  ZIG_DOWNLOAD_START_SECONDS="$(download_now_seconds)"
  case "$ZIG_DOWNLOAD_START_SECONDS" in
    ''|*[!0-9]*)
      echo "Invalid download clock value: ${ZIG_DOWNLOAD_START_SECONDS}" >&2
      exit 1
      ;;
  esac
  ZIG_DOWNLOAD_DEADLINE_SECONDS=$((ZIG_DOWNLOAD_START_SECONDS + ZIG_DOWNLOAD_BUDGET_SECONDS))
  echo "Zig download budget: ${ZIG_DOWNLOAD_BUDGET_SECONDS}s"
  ZIG_MINISIGN_AVAILABLE=0
  if command -v minisign >/dev/null 2>&1; then
    ZIG_MINISIGN_AVAILABLE=1
  fi
  ZIG_RESOLVED_SHA256="$(resolve_zig_sha256)"
  ZIG_CACHED_TAR=""
  ZIG_CACHED_SIG=""
  if [ -n "$ZIG_TARBALL_CACHE_DIR" ]; then
    ZIG_CACHED_TAR="${ZIG_TARBALL_CACHE_DIR}/${ZIG_NAME}.tar.xz"
    ZIG_CACHED_SIG="${ZIG_CACHED_TAR}.minisig"
  fi
  ZIG_FROM_CACHE=0
  if [ -n "$ZIG_CACHED_TAR" ] && [ -f "$ZIG_CACHED_TAR" ]; then
    copy_cow_file "$ZIG_CACHED_TAR" "$ZIG_TAR"
    if verify_zig_sha256 "$ZIG_RESOLVED_SHA256" >/dev/null 2>&1; then
      ZIG_FROM_CACHE=1
      echo "Using the verified cached Zig tarball ${ZIG_CACHED_TAR}"
    else
      echo "Cached Zig tarball ${ZIG_CACHED_TAR} does not match the expected SHA-256; discarding it" >&2
      rm -f "$ZIG_TAR" "$ZIG_CACHED_TAR" "$ZIG_CACHED_SIG"
    fi
  fi
  # The CI cache bucket holds every pinned tarball for every platform (scripts/ci/zig-tarball-r2.sh), so a
  # cold runner reads our own copy before the third-party mirrors: on 2026-11-24 all four mirrors ran at
  # 100-400 KB/s for the NIGHTLY signer (job 138863767001) and its 480 s budget ran out. Only a pinned
  # tarball is fetched, and it is checked against the pin like any other.
  ZIG_BUCKET_SIG=""
  ZIG_R2_SCRIPT="$SCRIPT_DIR/ci/zig-tarball-r2.sh"
  if [ "$ZIG_FROM_CACHE" -eq 0 ] && [ -f "$ZIG_R2_SCRIPT" ] && [ -z "$ZIG_EXPECTED_SHA256" ] &&
     [ "$ZIG_RESOLVED_SHA256" = "$(pinned_zig_file_sha256)" ]; then
    ZIG_BUCKET_DIR="${ZIG_WORK_ROOT}/bucket"
    bash "$ZIG_R2_SCRIPT" fetch "$ZIG_NAME" "$ZIG_BUCKET_DIR" || true
    if [ -f "${ZIG_BUCKET_DIR}/${ZIG_NAME}.tar.xz" ]; then
      copy_cow_file "${ZIG_BUCKET_DIR}/${ZIG_NAME}.tar.xz" "$ZIG_TAR"
      if verify_zig_sha256 "$ZIG_RESOLVED_SHA256" >/dev/null 2>&1; then
        ZIG_FROM_CACHE=1
        echo "Using the verified Zig tarball from the CI cache bucket"
        [ -f "${ZIG_BUCKET_DIR}/${ZIG_NAME}.tar.xz.minisig" ] && ZIG_BUCKET_SIG="${ZIG_BUCKET_DIR}/${ZIG_NAME}.tar.xz.minisig"
        if [ -n "$ZIG_CACHED_TAR" ]; then
          mkdir -p "$ZIG_TARBALL_CACHE_DIR"
          copy_cow_file "$ZIG_TAR" "${ZIG_CACHED_TAR}.tmp.$$" && mv -f "${ZIG_CACHED_TAR}.tmp.$$" "$ZIG_CACHED_TAR"
          if [ -n "$ZIG_BUCKET_SIG" ]; then copy_cow_file "$ZIG_BUCKET_SIG" "$ZIG_CACHED_SIG"; fi
        fi
      else
        echo "The CI cache bucket's Zig tarball does not match the expected SHA-256; downloading it" >&2
        rm -f "$ZIG_TAR"
      fi
    fi
  fi
  if [ "$ZIG_FROM_CACHE" -eq 0 ]; then
    download_zig_artifact "" "$ZIG_TAR"
    verify_zig_sha256 "$ZIG_RESOLVED_SHA256"
    if [ -n "$ZIG_CACHED_TAR" ]; then
      mkdir -p "$ZIG_TARBALL_CACHE_DIR"
      copy_cow_file "$ZIG_TAR" "${ZIG_CACHED_TAR}.tmp.$$" && mv -f "${ZIG_CACHED_TAR}.tmp.$$" "$ZIG_CACHED_TAR"
    fi
  fi

  if [ "$ZIG_MINISIGN_AVAILABLE" -eq 1 ]; then
    if [ -n "$ZIG_CACHED_SIG" ] && [ -f "$ZIG_CACHED_SIG" ]; then
      cp "$ZIG_CACHED_SIG" "$ZIG_SIG"
    elif [ -n "$ZIG_BUCKET_SIG" ]; then
      cp "$ZIG_BUCKET_SIG" "$ZIG_SIG"
    else
      download_zig_artifact ".minisig" "$ZIG_SIG"
      if [ -n "$ZIG_CACHED_SIG" ]; then cp "$ZIG_SIG" "$ZIG_CACHED_SIG"; fi
    fi
    minisign -Vm "$ZIG_TAR" -x "$ZIG_SIG" -P "$ZIG_MINISIGN_PUBLIC_KEY"
  else
    echo "minisign not found; verified Zig tarball with SHA-256 from ${ZIG_INDEX_URL}"
  fi

  rm -rf "$ZIG_DIR"
  tar xf "$ZIG_TAR" -C "$ZIG_WORK_ROOT"
}

use_fleet_zig_tree || true
if [ "$ZIG_FROM_FLEET_TREE" -eq 0 ] && ! restore_zig_tree_from_bucket; then
  install_downloaded_zig_tree
fi
patch_zig_std "$ZIG_DIR/lib"
# The system zig (/usr/local/bin/zig) is the classic ghostty submodule's Zig.
# A host that runs both classic and ghostty-next jobs must keep it: a job that
# needs another Zig installs it job-locally, so it never swaps the system zig
# under a concurrent classic job.
system_zig_version="$(GHOSTTY_ZIG_SOURCE=ghostty ghostty_minimum_zig_version "$REPO_ROOT" 2>/dev/null || true)"
if [ -n "$system_zig_version" ] && [ "$ZIG_REQUIRED" != "$system_zig_version" ] && [ "${ZIG_FORCE_LOCAL_INSTALL:-0}" != "1" ]; then
  echo "zig ${ZIG_REQUIRED} differs from the classic ghostty zig ${system_zig_version}; installing it job-locally"
  ZIG_FORCE_LOCAL_INSTALL=1
fi

# `sudo -n true` alone is no proof the install's own writes run without a password: a sudoers rule for a few
# commands, or a ticket cached from an earlier job, passes it and then asks one at `sudo mkdir` (2026-12-10,
# terminal suites job 149188502282 on a Mac runner: "sudo: a terminal is required to read the password").
# The probe is the install's first write itself; a refusal there installs job-locally, with ZIG_DIR untouched.
sudo_can_install_system_zig() {
  command -v sudo >/dev/null 2>&1 || return 1
  sudo -n true >/dev/null 2>&1 || return 1
  case "$ZIG_SYSTEM_PREFIX" in
    /?*) ;;
    *) return 0 ;; # install_zig_with_sudo refuses an unsafe prefix with its own message
  esac
  sudo -n mkdir -p "${ZIG_SYSTEM_PREFIX}/bin" "${ZIG_SYSTEM_PREFIX}/lib" >/dev/null 2>&1
}

# Without the classic manifest (a ghostty-next-only checkout, as the pool's
# Actions-fallback compile jobs) the owner of the system zig is unknown: it is
# the classic Zig other runner slots on this host use. Replacing it under them
# failed 8 pool jobs on 2026-12-11 ("lib_dir is incomplete" right after a cache
# restore), so only an absent or same-version system zig is replaced; anything
# else installs job-locally.
if [ "${ZIG_FORCE_LOCAL_INSTALL:-0}" != "1" ] && [ -z "$system_zig_version" ] &&
   [ -e "${ZIG_SYSTEM_PREFIX}/bin/zig" ]; then
  current_system_zig="$("${ZIG_SYSTEM_PREFIX}/bin/zig" version 2>/dev/null || true)"
  if [ "$current_system_zig" != "$ZIG_REQUIRED" ]; then
    echo "system zig ${ZIG_SYSTEM_PREFIX}/bin/zig is ${current_system_zig:-unreadable}, not ${ZIG_REQUIRED}, and the classic ghostty manifest is absent; installing zig ${ZIG_REQUIRED} job-locally"
    ZIG_FORCE_LOCAL_INSTALL=1
  fi
fi

if [ "${ZIG_FORCE_LOCAL_INSTALL:-0}" != "1" ] && sudo_can_install_system_zig; then
  if install_zig_with_sudo; then
    exit 0
  fi
  # The check already named what is missing; a job-local install from a fresh tree still lets the job run.
  echo "zig ${ZIG_REQUIRED}: the system install failed; installing it job-locally instead" >&2
  if ! zig_tree_is_complete "$ZIG_DIR"; then
    refetch_zig_tree
  fi
  ZIG_FORCE_LOCAL_INSTALL=1
fi
install_zig_without_sudo
