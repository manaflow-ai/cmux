#!/usr/bin/env bash
# Behavioral guard for installing verified Zig on CI runners without sudo.
set -euo pipefail
# A fleet Mac's prebaked Zig trees (install-zig-ci.sh ZIG_FLEET_TOOLS_DIR) must not answer for these fakes.
export ZIG_FLEET_TOOLS_DIR=""

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TMP_DIR="$(mktemp -d)"
# The installer accepts only a Zig version the license review recorded
# (cmux-tui/build-support/notices/toolchains/toolchains.json). Run a copy in a
# fixture repository root that records the fixture version, so no installed
# Zig of a real version can stand in for the download under test.
FIXTURE_REPO="$TMP_DIR/repo"
mkdir -p "$FIXTURE_REPO/scripts" "$FIXTURE_REPO/cmux-tui/build-support/notices/toolchains"
cp "$ROOT_DIR/scripts/install-zig-ci.sh" "$ROOT_DIR/scripts/ghostty-zig-version.sh" "$FIXTURE_REPO/scripts/"
printf '{"zig": [{"ci_version": "99.99.99"}]}\n' > "$FIXTURE_REPO/cmux-tui/build-support/notices/toolchains/toolchains.json"
SCRIPT="$FIXTURE_REPO/scripts/install-zig-ci.sh"
# The installer's shared temp root is /tmp (its fallback install root, and the shared extraction folder it
# must not touch). The copy runs with every /tmp path moved to a simulated shared folder (sticky and
# world-writable, like /tmp), so this test never makes or deletes a fixed name in the real /tmp, where it
# could hit another user's files or a concurrent job's install.
SHARED_TMP="$TMP_DIR/shared-tmp"
mkdir -p "$SHARED_TMP"
chmod 1777 "$SHARED_TMP"
grep -Fq '/tmp/cmux-zig-ci' "$SCRIPT" || { echo "FAIL: the Zig installer no longer falls back to its cmux-zig-ci folder in /tmp" >&2; exit 1; }
python3 - "$SCRIPT" "$SHARED_TMP" <<'PY'
import re, sys
path, root = sys.argv[1:]
with open(path) as handle:
    text = handle.read()
moved = re.sub(r"""(?<![\w.$/])/tmp(?=[/"'}\s]|$)""", lambda _: root, text, flags=re.M)
if moved == text:
    sys.exit("install-zig-ci.sh names no /tmp path to move")
with open(path, "w") as handle:
    handle.write(moved)
PY

cleanup() {
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

canonical_install_root() {
  local root="$1"
  mkdir -p "$(dirname "$root")"
  printf '%s/%s\n' "$(cd "$(dirname "$root")" && pwd -P)" "$(basename "$root")"
}

archive_sha256() {
  local archive="$1"
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$archive" | awk '{print $1}'
  else
    sha256sum "$archive" | awk '{print $1}'
  fi
}

ZIG_REQUIRED="99.99.99"
case "$(uname -s)" in
  Darwin) ZIG_OS="macos" ;;
  Linux) ZIG_OS="linux" ;;
  *)
    echo "Unsupported test operating system: $(uname -s)" >&2
    exit 1
    ;;
esac

case "$(uname -m)" in
  arm64 | aarch64) ZIG_ARCH="aarch64" ;;
  x86_64) ZIG_ARCH="x86_64" ;;
  *)
    echo "Unsupported test architecture: $(uname -m)" >&2
    exit 1
    ;;
esac

FIXTURE_ROOT="$TMP_DIR/fixture"
ZIG_NAME="zig-${ZIG_ARCH}-${ZIG_OS}-${ZIG_REQUIRED}"
ARCHIVE="$TMP_DIR/${ZIG_NAME}.tar.xz"
DEFAULT_INSTALL_ROOT="$SHARED_TMP/cmux-zig-ci/$ZIG_NAME"
SHARED_TMP_ZIG_DIR="$SHARED_TMP/$ZIG_NAME"
SHARED_TMP_MARKER="$SHARED_TMP_ZIG_DIR/keep.txt"
BIN_DIR="$TMP_DIR/bin"
RUNNER_TEMP_DIR="$TMP_DIR/runner-temp"
GITHUB_PATH_FILE="$TMP_DIR/github-path"
GITHUB_ENV_FILE="$TMP_DIR/github-env"
OUTPUT_FILE="$TMP_DIR/output"
BROKEN_ZIG_LIB_DIR="$TMP_DIR/broken-zig-lib"
WRONG_VERSION_OUTPUT_FILE="$TMP_DIR/wrong-version-output"
WRONG_VERSION_GITHUB_PATH_FILE="$TMP_DIR/wrong-version-github-path"
WRONG_VERSION_GITHUB_ENV_FILE="$TMP_DIR/wrong-version-github-env"
WRONG_VERSION_RUNNER_TEMP_DIR="$TMP_DIR/wrong-version-runner-temp"
WRONG_VERSION_LIB_DIR="$TMP_DIR/wrong-version-zig-lib"
SUDO_OUTPUT_FILE="$TMP_DIR/sudo-output"
SUDO_GITHUB_PATH_FILE="$TMP_DIR/sudo-github-path"
SUDO_GITHUB_ENV_FILE="$TMP_DIR/sudo-github-env"
SUDO_SYSTEM_PREFIX="$TMP_DIR/system-prefix"
FORCE_LOCAL_OUTPUT_FILE="$TMP_DIR/force-local-output"
FORCE_LOCAL_GITHUB_PATH_FILE="$TMP_DIR/force-local-github-path"
FORCE_LOCAL_GITHUB_ENV_FILE="$TMP_DIR/force-local-github-env"
FORCE_LOCAL_INSTALL_PARENT="$TMP_DIR/force-local-install"
FORCE_LOCAL_MARKER="$FORCE_LOCAL_INSTALL_PARENT/keep.txt"
DEFAULT_OUTPUT_FILE="$TMP_DIR/default-output"
DEFAULT_GITHUB_PATH_FILE="$TMP_DIR/default-github-path"
DEFAULT_GITHUB_ENV_FILE="$TMP_DIR/default-github-env"
SUDO_LOG="$TMP_DIR/sudo.log"

mkdir -p "$FIXTURE_ROOT/$ZIG_NAME/lib/std" "$BIN_DIR" "$RUNNER_TEMP_DIR" "$WRONG_VERSION_RUNNER_TEMP_DIR" "$WRONG_VERSION_LIB_DIR/std"
rm -rf "$SHARED_TMP_ZIG_DIR"
mkdir -p "$SHARED_TMP_ZIG_DIR"
printf 'shared temp marker\n' > "$SHARED_TMP_MARKER"
cat > "$FIXTURE_ROOT/$ZIG_NAME/zig" <<EOF
#!/usr/bin/env bash
set -euo pipefail
# The hosted Linux Zig 0.16 invocation can report a false lib_dir from its env command;
# the installer must validate the extracted install root directly.
self="\$0"
case "\${1:-}" in
  version)
    echo "$ZIG_REQUIRED"
    ;;
  env)
    printf '.{\\n    .lib_dir = "%s",\\n}\\n' "$BROKEN_ZIG_LIB_DIR"
    ;;
  *)
    echo "$ZIG_REQUIRED"
    ;;
esac
EOF
chmod +x "$FIXTURE_ROOT/$ZIG_NAME/zig"
printf 'lib fixture\n' > "$FIXTURE_ROOT/$ZIG_NAME/lib/fixture.txt"
printf 'std fixture\n' > "$FIXTURE_ROOT/$ZIG_NAME/lib/std/std.zig"
printf 'wrong version std fixture\n' > "$WRONG_VERSION_LIB_DIR/std/std.zig"
(cd "$FIXTURE_ROOT" && tar -cf "$ARCHIVE" "$ZIG_NAME")
ARCHIVE_SHA256="$(archive_sha256 "$ARCHIVE")"

cat > "$BIN_DIR/curl" <<EOF
#!/usr/bin/env bash
set -euo pipefail
OUTPUT=""
while [ "\$#" -gt 0 ]; do
  case "\$1" in
    --output)
      OUTPUT="\$2"
      shift 2
      ;;
    *)
      shift
      ;;
  esac
done
if [ -z "\$OUTPUT" ]; then
  echo "curl stub missing --output" >&2
  exit 1
fi
cp "$ARCHIVE" "\$OUTPUT"
EOF
chmod +x "$BIN_DIR/curl"

cat > "$BIN_DIR/zig" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
case "${1:-}" in
  version)
    printf '%s\n' "${FAKE_ZIG_VERSION:?}"
    ;;
  env)
    printf '{"lib_dir":"%s"}\n' "${FAKE_ZIG_LIB_DIR:?}"
    ;;
  *)
    echo "unexpected fake zig invocation: $*" >&2
    exit 1
    ;;
esac
EOF
chmod +x "$BIN_DIR/zig"

cat > "$BIN_DIR/sudo" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
chmod +x "$BIN_DIR/sudo"

PATH="$BIN_DIR:/usr/bin:/bin" \
  RUNNER_TEMP="$RUNNER_TEMP_DIR" \
  GITHUB_PATH="$GITHUB_PATH_FILE" \
  GITHUB_ENV="$GITHUB_ENV_FILE" \
  FAKE_ZIG_VERSION="$ZIG_REQUIRED" \
  FAKE_ZIG_LIB_DIR="$BROKEN_ZIG_LIB_DIR" \
  ZIG_REQUIRED="$ZIG_REQUIRED" \
  ZIG_EXPECTED_SHA256="$ARCHIVE_SHA256" \
  ZIG_MIRROR_URL="https://example.invalid/$ZIG_NAME.tar.xz" \
  "$SCRIPT" > "$OUTPUT_FILE" 2>&1

INSTALLED_ZIG="$RUNNER_TEMP_DIR/$ZIG_NAME/zig"
EXPECTED_INSTALLED_ZIG="$(canonical_install_root "$RUNNER_TEMP_DIR/$ZIG_NAME")/zig"
if [ ! -x "$INSTALLED_ZIG" ]; then
  cat "$OUTPUT_FILE"
  echo "FAIL: zig was not installed under RUNNER_TEMP" >&2
  exit 1
fi

if ! grep -Fxq "$(dirname "$EXPECTED_INSTALLED_ZIG")" "$GITHUB_PATH_FILE"; then
  cat "$OUTPUT_FILE"
  echo "FAIL: installer did not publish the local zig bin dir to GITHUB_PATH" >&2
  exit 1
fi

if ! grep -Fxq "CMUX_ZIG=$EXPECTED_INSTALLED_ZIG" "$GITHUB_ENV_FILE"; then
  cat "$OUTPUT_FILE"
  echo "FAIL: installer did not publish CMUX_ZIG" >&2
  exit 1
fi

if ! grep -Fq "sudo unavailable; installing zig under" "$OUTPUT_FILE"; then
  cat "$OUTPUT_FILE"
  echo "FAIL: installer did not report local fallback" >&2
  exit 1
fi

if grep -Fq "already installed at" "$OUTPUT_FILE"; then
  cat "$OUTPUT_FILE"
  echo "FAIL: installer accepted a broken existing zig whose lib_dir lacks std/std.zig" >&2
  exit 1
fi

if [ ! -f "$SHARED_TMP_MARKER" ]; then
  cat "$OUTPUT_FILE"
  echo "FAIL: installer touched the shared /tmp Zig extraction directory" >&2
  exit 1
fi

PATH="$BIN_DIR:/usr/bin:/bin" \
  RUNNER_TEMP="$WRONG_VERSION_RUNNER_TEMP_DIR" \
  GITHUB_PATH="$WRONG_VERSION_GITHUB_PATH_FILE" \
  GITHUB_ENV="$WRONG_VERSION_GITHUB_ENV_FILE" \
  FAKE_ZIG_VERSION="98.98.98" \
  FAKE_ZIG_LIB_DIR="$WRONG_VERSION_LIB_DIR" \
  ZIG_REQUIRED="$ZIG_REQUIRED" \
  ZIG_EXPECTED_SHA256="$ARCHIVE_SHA256" \
  ZIG_MIRROR_URL="https://example.invalid/$ZIG_NAME.tar.xz" \
  "$SCRIPT" > "$WRONG_VERSION_OUTPUT_FILE" 2>&1

WRONG_VERSION_INSTALL_ROOT="$WRONG_VERSION_RUNNER_TEMP_DIR/$ZIG_NAME"
EXPECTED_WRONG_VERSION_INSTALL_ROOT="$(canonical_install_root "$WRONG_VERSION_INSTALL_ROOT")"
if [ ! -x "$WRONG_VERSION_INSTALL_ROOT/zig" ]; then
  cat "$WRONG_VERSION_OUTPUT_FILE"
  echo "FAIL: wrong-version existing zig did not fall back to a verified install" >&2
  exit 1
fi

if grep -Fq "already installed at" "$WRONG_VERSION_OUTPUT_FILE"; then
  cat "$WRONG_VERSION_OUTPUT_FILE"
  echo "FAIL: installer accepted a wrong-version existing zig whose lib_dir looked complete" >&2
  exit 1
fi

if ! grep -Fxq "$EXPECTED_WRONG_VERSION_INSTALL_ROOT" "$WRONG_VERSION_GITHUB_PATH_FILE"; then
  cat "$WRONG_VERSION_OUTPUT_FILE"
  echo "FAIL: wrong-version fallback did not publish the verified local zig bin dir to GITHUB_PATH" >&2
  exit 1
fi

cat > "$BIN_DIR/sudo" <<EOF
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "\$*" >> "$SUDO_LOG"
if [ "\${1:-}" = "-n" ]; then
  shift
fi
exec "\$@"
EOF
chmod +x "$BIN_DIR/sudo"
rm -f "$SUDO_LOG"

PATH="$BIN_DIR:/usr/bin:/bin" \
  RUNNER_TEMP="$RUNNER_TEMP_DIR" \
  GITHUB_PATH="$SUDO_GITHUB_PATH_FILE" \
  GITHUB_ENV="$SUDO_GITHUB_ENV_FILE" \
  FAKE_ZIG_VERSION="$ZIG_REQUIRED" \
  FAKE_ZIG_LIB_DIR="$BROKEN_ZIG_LIB_DIR" \
  ZIG_REQUIRED="$ZIG_REQUIRED" \
  ZIG_EXPECTED_SHA256="$ARCHIVE_SHA256" \
  ZIG_SYSTEM_PREFIX="$SUDO_SYSTEM_PREFIX" \
  ZIG_MIRROR_URL="https://example.invalid/$ZIG_NAME.tar.xz" \
  "$SCRIPT" > "$SUDO_OUTPUT_FILE" 2>&1

EXPECTED_SUDO_BIN_DIR="$(cd "$SUDO_SYSTEM_PREFIX/bin" && pwd)"
EXPECTED_SUDO_LIB_DIR="$(canonical_install_root "$SUDO_SYSTEM_PREFIX/lib/$ZIG_NAME/lib")"
if [ ! -x "$SUDO_SYSTEM_PREFIX/bin/zig" ]; then
  cat "$SUDO_OUTPUT_FILE"
  echo "FAIL: sudo install did not publish an executable zig in the system bin dir" >&2
  exit 1
fi

if [ "$(canonical_install_root "$(readlink "$SUDO_SYSTEM_PREFIX/lib/zig")")" != "$EXPECTED_SUDO_LIB_DIR" ]; then
  cat "$SUDO_OUTPUT_FILE"
  echo "FAIL: sudo install did not preserve the system Zig lib_dir symlink" >&2
  exit 1
fi

if [ ! -f "$SUDO_SYSTEM_PREFIX/lib/$ZIG_NAME/lib/std/std.zig" ]; then
  cat "$SUDO_OUTPUT_FILE"
  echo "FAIL: sudo-installed zig is missing std/std.zig in its extracted root" >&2
  exit 1
fi

if ! grep -Fxq "$EXPECTED_SUDO_BIN_DIR" "$SUDO_GITHUB_PATH_FILE"; then
  cat "$SUDO_OUTPUT_FILE"
  echo "FAIL: sudo install did not publish the system zig bin dir to GITHUB_PATH" >&2
  exit 1
fi

if ! grep -Fxq "CMUX_ZIG=$EXPECTED_SUDO_BIN_DIR/zig" "$SUDO_GITHUB_ENV_FILE"; then
  cat "$SUDO_OUTPUT_FILE"
  echo "FAIL: sudo install did not publish CMUX_ZIG" >&2
  exit 1
fi

# A ghostty-next-only checkout (no classic ghostty manifest, as the pool's
# fallback compile jobs) on a host whose shared system zig is another version:
# 8 pool jobs replaced that zig under the VM's other runner and failed "lib_dir
# is incomplete" (2026-12-11, e.g. job 149734275865). The system zig stays, and
# this job installs job-locally.
SHARED_SYSTEM_PREFIX="$TMP_DIR/shared-system-prefix"
SHARED_RUNNER_TEMP="$TMP_DIR/shared-system-runner-temp"
SHARED_OUTPUT_FILE="$TMP_DIR/shared-system-output"
mkdir -p "$SHARED_SYSTEM_PREFIX/bin" "$SHARED_RUNNER_TEMP"
printf '%s\n' '#!/bin/sh' 'echo 0.16.0' > "$SHARED_SYSTEM_PREFIX/bin/zig"
chmod +x "$SHARED_SYSTEM_PREFIX/bin/zig"
rm -f "$SUDO_LOG"
if ! PATH="$BIN_DIR:/usr/bin:/bin" \
  RUNNER_TEMP="$SHARED_RUNNER_TEMP" \
  GITHUB_PATH="$TMP_DIR/shared-system-github-path" \
  GITHUB_ENV="$TMP_DIR/shared-system-github-env" \
  FAKE_ZIG_VERSION="$ZIG_REQUIRED" \
  FAKE_ZIG_LIB_DIR="$BROKEN_ZIG_LIB_DIR" \
  ZIG_REQUIRED="$ZIG_REQUIRED" \
  ZIG_EXPECTED_SHA256="$ARCHIVE_SHA256" \
  ZIG_SYSTEM_PREFIX="$SHARED_SYSTEM_PREFIX" \
  ZIG_MIRROR_URL="https://example.invalid/$ZIG_NAME.tar.xz" \
  "$SCRIPT" > "$SHARED_OUTPUT_FILE" 2>&1; then
  cat "$SHARED_OUTPUT_FILE"
  echo "FAIL: the install failed beside a shared system zig of another version" >&2
  exit 1
fi
if [ "$("$SHARED_SYSTEM_PREFIX/bin/zig" version)" != "0.16.0" ] || [ -e "$SHARED_SYSTEM_PREFIX/lib/$ZIG_NAME" ] ||
   ! grep -Fq "the classic ghostty manifest is absent; installing zig $ZIG_REQUIRED job-locally" "$SHARED_OUTPUT_FILE" ||
   [ ! -x "$SHARED_RUNNER_TEMP/$ZIG_NAME/zig" ]; then
  cat "$SHARED_OUTPUT_FILE"
  echo "FAIL: a ghostty-next-only install replaced the shared system zig instead of installing job-locally" >&2
  exit 1
fi

# A runner whose sudo answers `sudo -n true` but asks a password for the install's own writes (a sudoers rule
# for a few commands, or a cached ticket): the terminal suites job 149188502282 on a Mac runner (2026-12-10)
# passed the `sudo -n true` probe, then stopped at
# "sudo: a terminal is required to read the password". The install stays job-local instead.
PARTIAL_SUDO_RUNNER_TEMP="$TMP_DIR/partial-sudo-runner-temp"
PARTIAL_SUDO_OUTPUT_FILE="$TMP_DIR/partial-sudo-output"
PARTIAL_SUDO_PREFIX="$TMP_DIR/partial-sudo-prefix"
mkdir -p "$PARTIAL_SUDO_RUNNER_TEMP"
cat > "$BIN_DIR/sudo" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$SUDO_LOG"
if [ "\$*" = "-n true" ]; then
  exit 0
fi
if [ "\${1:-}" = "-n" ]; then
  echo "sudo: a password is required" >&2
else
  echo "sudo: a terminal is required to read the password; either use the -S option to read from standard input or configure an askpass helper" >&2
fi
exit 1
EOF
chmod +x "$BIN_DIR/sudo"
rm -f "$SUDO_LOG"
if ! PATH="$BIN_DIR:/usr/bin:/bin" \
  RUNNER_TEMP="$PARTIAL_SUDO_RUNNER_TEMP" \
  GITHUB_PATH="$TMP_DIR/partial-sudo-github-path" \
  GITHUB_ENV="$TMP_DIR/partial-sudo-github-env" \
  FAKE_ZIG_VERSION="$ZIG_REQUIRED" \
  FAKE_ZIG_LIB_DIR="$BROKEN_ZIG_LIB_DIR" \
  ZIG_REQUIRED="$ZIG_REQUIRED" \
  ZIG_EXPECTED_SHA256="$ARCHIVE_SHA256" \
  ZIG_SYSTEM_PREFIX="$PARTIAL_SUDO_PREFIX" \
  ZIG_MIRROR_URL="https://example.invalid/$ZIG_NAME.tar.xz" \
  "$SCRIPT" > "$PARTIAL_SUDO_OUTPUT_FILE" 2>&1; then
  cat "$PARTIAL_SUDO_OUTPUT_FILE"
  echo "FAIL: a sudo that passes \`sudo -n true\` but asks a password for the install failed the job" >&2
  exit 1
fi
if [ ! -x "$PARTIAL_SUDO_RUNNER_TEMP/$ZIG_NAME/zig" ]; then
  cat "$PARTIAL_SUDO_OUTPUT_FILE"
  echo "FAIL: a sudo that asks a password for the install did not install zig job-locally" >&2
  exit 1
fi
if grep -v '^-n ' "$SUDO_LOG" | grep -q .; then
  cat "$SUDO_LOG"
  echo "FAIL: the installer ran a sudo that could prompt for a password (every sudo call takes -n)" >&2
  exit 1
fi
if [ -e "$PARTIAL_SUDO_PREFIX/bin/zig" ]; then
  echo "FAIL: a refused sudo install left a system zig" >&2
  exit 1
fi

# A host's system zig belongs to the classic ghostty submodule. When the
# requested Zig differs from it, the install stays job-local even with sudo,
# so a ghostty-next job never swaps /usr/local/bin/zig under a classic job.
CLASSIC_PREFIX="$TMP_DIR/classic-system-prefix"
CLASSIC_RUNNER_TEMP="$TMP_DIR/classic-runner-temp"
CLASSIC_OUTPUT_FILE="$TMP_DIR/classic-output"
mkdir -p "$FIXTURE_REPO/ghostty" "$CLASSIC_RUNNER_TEMP"
printf '.{\n    .minimum_zig_version = "1.0.0",\n}\n' > "$FIXTURE_REPO/ghostty/build.zig.zon"
rm -f "$SUDO_LOG"
PATH="$BIN_DIR:/usr/bin:/bin" \
  RUNNER_TEMP="$CLASSIC_RUNNER_TEMP" \
  GITHUB_PATH="$TMP_DIR/classic-github-path" \
  GITHUB_ENV="$TMP_DIR/classic-github-env" \
  FAKE_ZIG_VERSION="0.0.0" \
  ZIG_REQUIRED="$ZIG_REQUIRED" \
  ZIG_EXPECTED_SHA256="$ARCHIVE_SHA256" \
  ZIG_SYSTEM_PREFIX="$CLASSIC_PREFIX" \
  ZIG_MIRROR_URL="https://example.invalid/$ZIG_NAME.tar.xz" \
  "$SCRIPT" > "$CLASSIC_OUTPUT_FILE" 2>&1
rm -f "$FIXTURE_REPO/ghostty/build.zig.zon"
if [ -e "$CLASSIC_PREFIX/bin/zig" ] || { [ -f "$SUDO_LOG" ] && grep -q "cp " "$SUDO_LOG"; }; then
  cat "$CLASSIC_OUTPUT_FILE"
  echo "FAIL: a zig that differs from the classic ghostty zig replaced the system zig" >&2
  exit 1
fi
if ! grep -Fq "installing it job-locally" "$CLASSIC_OUTPUT_FILE" ||
   [ ! -f "$CLASSIC_RUNNER_TEMP/$ZIG_NAME/lib/std/std.zig" ]; then
  cat "$CLASSIC_OUTPUT_FILE"
  echo "FAIL: a zig that differs from the classic ghostty zig was not installed job-locally" >&2
  exit 1
fi

rm -f "$SUDO_LOG"
mkdir -p "$FORCE_LOCAL_INSTALL_PARENT"
printf 'keep\n' > "$FORCE_LOCAL_MARKER"

PATH="$BIN_DIR:/usr/bin:/bin" \
  RUNNER_TEMP="$RUNNER_TEMP_DIR" \
  GITHUB_PATH="$FORCE_LOCAL_GITHUB_PATH_FILE" \
  GITHUB_ENV="$FORCE_LOCAL_GITHUB_ENV_FILE" \
  FAKE_ZIG_VERSION="$ZIG_REQUIRED" \
  FAKE_ZIG_LIB_DIR="$BROKEN_ZIG_LIB_DIR" \
  ZIG_REQUIRED="$ZIG_REQUIRED" \
  ZIG_EXPECTED_SHA256="$ARCHIVE_SHA256" \
  ZIG_FORCE_LOCAL_INSTALL=1 \
  ZIG_INSTALL_ROOT="$FORCE_LOCAL_INSTALL_PARENT" \
  ZIG_MIRROR_URL="https://example.invalid/$ZIG_NAME.tar.xz" \
  "$SCRIPT" > "$FORCE_LOCAL_OUTPUT_FILE" 2>&1

FORCE_LOCAL_INSTALL_ROOT="$FORCE_LOCAL_INSTALL_PARENT/$ZIG_NAME"
EXPECTED_FORCE_LOCAL_INSTALL_ROOT="$(canonical_install_root "$FORCE_LOCAL_INSTALL_ROOT")"
if [ ! -x "$FORCE_LOCAL_INSTALL_ROOT/zig" ]; then
  cat "$FORCE_LOCAL_OUTPUT_FILE"
  echo "FAIL: force-local install did not install zig under ZIG_INSTALL_ROOT" >&2
  exit 1
fi

if [ ! -f "$FORCE_LOCAL_MARKER" ]; then
  cat "$FORCE_LOCAL_OUTPUT_FILE"
  echo "FAIL: force-local install deleted unrelated parent directory contents" >&2
  exit 1
fi

if [ -s "$SUDO_LOG" ]; then
  cat "$FORCE_LOCAL_OUTPUT_FILE"
  cat "$SUDO_LOG"
  echo "FAIL: force-local install invoked sudo" >&2
  exit 1
fi

if ! grep -Fq "ZIG_FORCE_LOCAL_INSTALL=1; installing zig under" "$FORCE_LOCAL_OUTPUT_FILE"; then
  cat "$FORCE_LOCAL_OUTPUT_FILE"
  echo "FAIL: force-local install did not report the forced local path" >&2
  exit 1
fi

if ! grep -Fxq "$EXPECTED_FORCE_LOCAL_INSTALL_ROOT" "$FORCE_LOCAL_GITHUB_PATH_FILE"; then
  cat "$FORCE_LOCAL_OUTPUT_FILE"
  echo "FAIL: force-local install did not publish the local zig bin dir to GITHUB_PATH" >&2
  exit 1
fi

if ! grep -Fxq "CMUX_ZIG=$EXPECTED_FORCE_LOCAL_INSTALL_ROOT/zig" "$FORCE_LOCAL_GITHUB_ENV_FILE"; then
  cat "$FORCE_LOCAL_OUTPUT_FILE"
  echo "FAIL: force-local install did not publish CMUX_ZIG" >&2
  exit 1
fi

cat > "$BIN_DIR/sudo" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
chmod +x "$BIN_DIR/sudo"
rm -rf "$DEFAULT_INSTALL_ROOT"

env -u RUNNER_TEMP -u ZIG_FORCE_LOCAL_INSTALL -u ZIG_INSTALL_ROOT \
  PATH="$BIN_DIR:/usr/bin:/bin" \
  GITHUB_PATH="$DEFAULT_GITHUB_PATH_FILE" \
  GITHUB_ENV="$DEFAULT_GITHUB_ENV_FILE" \
  FAKE_ZIG_VERSION="$ZIG_REQUIRED" \
  FAKE_ZIG_LIB_DIR="$BROKEN_ZIG_LIB_DIR" \
  ZIG_REQUIRED="$ZIG_REQUIRED" \
  ZIG_EXPECTED_SHA256="$ARCHIVE_SHA256" \
  ZIG_MIRROR_URL="https://example.invalid/$ZIG_NAME.tar.xz" \
  "$SCRIPT" > "$DEFAULT_OUTPUT_FILE" 2>&1

EXPECTED_DEFAULT_INSTALL_ROOT="$(canonical_install_root "$DEFAULT_INSTALL_ROOT")"
if [ ! -x "$DEFAULT_INSTALL_ROOT/zig" ]; then
  cat "$DEFAULT_OUTPUT_FILE"
  echo "FAIL: missing RUNNER_TEMP did not install zig under the distinct /tmp fallback root" >&2
  exit 1
fi

if ! grep -Fq "sudo unavailable; installing zig under $EXPECTED_DEFAULT_INSTALL_ROOT" "$DEFAULT_OUTPUT_FILE"; then
  cat "$DEFAULT_OUTPUT_FILE"
  echo "FAIL: missing RUNNER_TEMP fallback did not report the distinct /tmp install root" >&2
  exit 1
fi

if ! grep -Fxq "$EXPECTED_DEFAULT_INSTALL_ROOT" "$DEFAULT_GITHUB_PATH_FILE"; then
  cat "$DEFAULT_OUTPUT_FILE"
  echo "FAIL: missing RUNNER_TEMP fallback did not publish the local zig bin dir to GITHUB_PATH" >&2
  exit 1
fi

if ! grep -Fxq "CMUX_ZIG=$EXPECTED_DEFAULT_INSTALL_ROOT/zig" "$DEFAULT_GITHUB_ENV_FILE"; then
  cat "$DEFAULT_OUTPUT_FILE"
  echo "FAIL: missing RUNNER_TEMP fallback did not publish CMUX_ZIG" >&2
  exit 1
fi

# ZIG_KEEP_DIR: the first force-local install keeps the verified tree at the version-pinned path, and
# a later job reuses it with no download (a failing curl stands in for the network) and no extraction.
KEEP_DIR="$TMP_DIR/keep"
KEEP_ENV_FILE="$TMP_DIR/keep-github-env"
KEEP_OUTPUT_FILE="$TMP_DIR/keep-output"
run_keep() {
  PATH="$BIN_DIR:/usr/bin:/bin" \
    RUNNER_TEMP="$TMP_DIR/keep-runner-temp-$1" \
    GITHUB_PATH="$TMP_DIR/keep-github-path" \
    GITHUB_ENV="$KEEP_ENV_FILE" \
    FAKE_ZIG_VERSION="0.0.0" \
    ZIG_REQUIRED="$ZIG_REQUIRED" \
    ZIG_EXPECTED_SHA256="$ARCHIVE_SHA256" \
    ZIG_FORCE_LOCAL_INSTALL=1 \
    ZIG_PUBLISH_ENV=CMUX_VT_ZIG \
    ZIG_KEEP_DIR="$KEEP_DIR" \
    ZIG_MIRROR_URL="https://example.invalid/$ZIG_NAME.tar.xz" \
    "$SCRIPT" > "$KEEP_OUTPUT_FILE" 2>&1
}
mkdir -p "$TMP_DIR/keep-runner-temp-1" "$TMP_DIR/keep-runner-temp-2" "$TMP_DIR/keep-runner-temp-3"
run_keep 1 || { cat "$KEEP_OUTPUT_FILE"; echo "FAIL: the first ZIG_KEEP_DIR install failed" >&2; exit 1; }
EXPECTED_KEEP_ROOT="$(canonical_install_root "$KEEP_DIR/$ZIG_NAME")"
if [ ! -x "$KEEP_DIR/$ZIG_NAME/zig" ] || ! grep -Fq "kept zig $ZIG_REQUIRED at" "$KEEP_OUTPUT_FILE" ||
   [ "$(cat "$KEEP_DIR/$ZIG_NAME/.cmux-zig-tarball-sha256")" != "$ARCHIVE_SHA256" ] ||
   ! grep -Fxq "CMUX_VT_ZIG=$EXPECTED_KEEP_ROOT/zig" "$KEEP_ENV_FILE"; then
  cat "$KEEP_OUTPUT_FILE"
  echo "FAIL: a ZIG_KEEP_DIR install did not keep and publish the verified tree at its pinned path" >&2
  exit 1
fi
mv "$BIN_DIR/curl" "$BIN_DIR/curl.ok"
printf '#!/usr/bin/env bash\necho "curl called: $*" >&2\nexit 7\n' > "$BIN_DIR/curl"
chmod +x "$BIN_DIR/curl"
: > "$KEEP_ENV_FILE"
run_keep 2 || { cat "$KEEP_OUTPUT_FILE"; echo "FAIL: a kept Zig did not answer with the network down" >&2; exit 1; }
if ! grep -Fq "already kept at" "$KEEP_OUTPUT_FILE" || grep -Fq "Installing verified" "$KEEP_OUTPUT_FILE" ||
   ! grep -Fxq "CMUX_VT_ZIG=$EXPECTED_KEEP_ROOT/zig" "$KEEP_ENV_FILE"; then
  cat "$KEEP_OUTPUT_FILE"
  echo "FAIL: a later job did not reuse the kept Zig without downloading" >&2
  exit 1
fi
# A kept tree from another tarball (its marker names another SHA-256) is never reused.
printf 'not-the-pinned-sha\n' > "$KEEP_DIR/$ZIG_NAME/.cmux-zig-tarball-sha256"
if run_keep 3 || grep -Fq "already kept at" "$KEEP_OUTPUT_FILE"; then
  cat "$KEEP_OUTPUT_FILE"
  echo "FAIL: a kept Zig whose marker names another tarball was reused" >&2
  exit 1
fi
mv -f "$BIN_DIR/curl.ok" "$BIN_DIR/curl"
run_keep 3 || { cat "$KEEP_OUTPUT_FILE"; echo "FAIL: a stale kept Zig was not replaced" >&2; exit 1; }
if [ "$(cat "$KEEP_DIR/$ZIG_NAME/.cmux-zig-tarball-sha256")" != "$ARCHIVE_SHA256" ] ||
   ls -a "$KEEP_DIR" | grep -q "^\.$ZIG_NAME\."; then
  cat "$KEEP_OUTPUT_FILE"
  echo "FAIL: a stale kept Zig was not replaced cleanly" >&2
  exit 1
fi

echo "PASS: install-zig-ci rejects broken or wrong-version existing zig, validates sudo lib_dir, falls back locally, isolates shared /tmp extraction, honors ZIG_FORCE_LOCAL_INSTALL, keeps the classic system zig, and handles missing RUNNER_TEMP, and keeps and reuses a ZIG_KEEP_DIR install"
