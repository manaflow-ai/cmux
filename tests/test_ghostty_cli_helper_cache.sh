#!/usr/bin/env bash
set -euo pipefail
# shellcheck source=scripts/cmux-next/tests/lib/git-fixture.sh
source "$(dirname "${BASH_SOURCE[0]}")/../scripts/cmux-next/tests/lib/git-fixture.sh"  # turns off git's background maintenance in temp repos

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/cmux-ghostty-helper-cache-test.XXXXXX")"
git_fixture_trap_exit 'rm -rf "$TMP_DIR"'
unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE \
  GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_PREFIX ZIG_REQUIRED

# Use a clean, owned repository: the developer's Ghostty tree can be absent or dirty.
FIXTURE_ROOT="$TMP_DIR/repo"
mkdir -p "$FIXTURE_ROOT/scripts" "$FIXTURE_ROOT/ghostty"
cp "$ROOT_DIR/scripts/build-ghostty-cli-helper.sh" "$ROOT_DIR/scripts/ghostty-zig-version.sh" "$FIXTURE_ROOT/scripts/"
mkdir -p "$FIXTURE_ROOT/scripts/cmux-next"
cp "$ROOT_DIR/scripts/cmux-next/zig-fetch-all.sh" "$FIXTURE_ROOT/scripts/cmux-next/"
touch "$FIXTURE_ROOT/ghostty/build.zig"
printf '.minimum_zig_version = "1.2.3",\n' > "$FIXTURE_ROOT/ghostty/build.zig.zon"
git -C "$FIXTURE_ROOT/ghostty" init -q
git -C "$FIXTURE_ROOT/ghostty" -c user.name=fixture -c user.email=fixture@example.invalid add .
git -C "$FIXTURE_ROOT/ghostty" -c user.name=fixture -c user.email=fixture@example.invalid commit -qm fixture
source "$ROOT_DIR/scripts/ghostty-zig-version.sh"
export FAKE_ZIG_VERSION="$(ghostty_minimum_zig_version "$FIXTURE_ROOT")"

FAKE_ZIG="$TMP_DIR/zig"
cat > "$FAKE_ZIG" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == "version" ]]; then
  echo "$FAKE_ZIG_VERSION"
  exit 0
fi
if [[ "${1:-}" == "build" && "${2:-}" == "--fetch=all" ]]; then
  # zig-fetch-all.sh's prefetch: record it, with the proxy it set in mirror-only mode.
  printf '%s proxy=%s\n' "$PWD" "${https_proxy:-}" >> "$FETCH_LOG"
  [[ "${FAKE_ZIG_FETCH_FAIL:-0}" == 0 ]] || exit 1
  exit 0
fi
if [[ "${1:-}" == "build" ]]; then
  [[ ! -f "${FETCH_LOG:-/nonexistent}" ]] || [[ -s "$FETCH_LOG" ]] || { echo "built before the prefetch" >&2; exit 1; }
  prefix=""
  previous=""
  for arg in "$@"; do
    if [[ "$previous" == "--prefix" ]]; then
      prefix="$arg"
      break
    fi
    previous="$arg"
  done
  [[ -n "$prefix" ]] || { echo "missing --prefix" >&2; exit 1; }
  mkdir -p "$prefix/bin"
  printf '#!/usr/bin/env bash\necho fake ghostty helper\n' > "$prefix/bin/ghostty"
  chmod +x "$prefix/bin/ghostty"
  exit 0
fi
echo "unsupported fake zig invocation" >&2
exit 1
EOF
chmod +x "$FAKE_ZIG"

export FETCH_LOG="$TMP_DIR/fetch.log"
: > "$FETCH_LOG"
export CMUX_ZIG_FETCH_BACKOFF_S=0 CMUX_ZIG_FETCH_ATTEMPTS=2
CACHE_DIR="$TMP_DIR/cache"
FIRST="$TMP_DIR/first"
SECOND="$TMP_DIR/second"
THIRD="$TMP_DIR/third"
FOURTH="$TMP_DIR/fourth"
FIFTH="$TMP_DIR/fifth"
SIXTH="$TMP_DIR/sixth"

probe_local_nightly_helper() (
  cd "$FIXTURE_ROOT"
  CMUX_ZIG="$FAKE_ZIG" CMUX_ZIG_SEED=0 NIGHTLY_COMPILE_ARCHS=arm64 \
  CMUX_GHOSTTY_HELPER_CACHE_DIR="$CACHE_DIR" \
  GITHUB_ENV="$TMP_DIR/nightly.env" GITHUB_STEP_SUMMARY="$TMP_DIR/nightly.summary" \
  PATH="$TMP_DIR/probe-tools:$PATH" \
    bash "$ROOT_DIR/scripts/ci/nightly-steps/helper-build.sh" --cache-only
)

mkdir -p "$TMP_DIR/probe-tools"
cat > "$TMP_DIR/probe-tools/lipo" <<'EOF'
#!/usr/bin/env bash
[[ "$#" == 3 && "$2" == -verify_arch && "$3" == arm64 && -x "$1" && "${FAKE_LIPO_REJECT:-}" != 1 ]]
EOF
cat > "$TMP_DIR/probe-tools/strip" <<'EOF'
#!/usr/bin/env bash
[[ "$#" == 3 && "$1" == -S && "$2" == -x && -x "$3" && "${FAKE_STRIP_REJECT:-}" != 1 ]]
EOF
chmod +x "$TMP_DIR/probe-tools/lipo" "$TMP_DIR/probe-tools/strip"
git -C "$FIXTURE_ROOT" init -q
git -C "$FIXTURE_ROOT" -c user.name=fixture -c user.email=fixture@example.invalid commit --allow-empty -qm fixture

: > "$TMP_DIR/nightly.env"
probe_local_nightly_helper > "$TMP_DIR/probe-cold.log" 2>&1
if [[ -s "$FETCH_LOG" || -s "$TMP_DIR/nightly.env" || -e "$FIXTURE_ROOT/nightly-helper/ghostty" ]]; then
  echo "FAIL: local probe must leave a cold cache for the normal fallback without building" >&2
  exit 1
fi

CMUX_ZIG="$FAKE_ZIG" \
CMUX_GHOSTTY_HELPER_CACHE_DIR="$CACHE_DIR" \
  "$FIXTURE_ROOT/scripts/build-ghostty-cli-helper.sh" \
  --target aarch64-macos --output "$FIRST" >"$TMP_DIR/first.log"
CMUX_ZIG="$FAKE_ZIG" \
CMUX_GHOSTTY_HELPER_CACHE_DIR="$CACHE_DIR" \
  "$FIXTURE_ROOT/scripts/build-ghostty-cli-helper.sh" \
  --target aarch64-macos --output "$SECOND" >"$TMP_DIR/second.log"

grep -q 'Building Ghostty CLI helper' "$TMP_DIR/first.log"
grep -q 'Reusing cached Ghostty CLI helper' "$TMP_DIR/second.log"
# The build prefetched Ghostty's packages once, in the Ghostty tree, before zig built; a cache hit fetched nothing.
[[ "$(wc -l < "$FETCH_LOG" | tr -d ' ')" == 1 ]] || { cat "$FETCH_LOG"; echo "FAIL: expected one prefetch" >&2; exit 1; }
grep -q "^$FIXTURE_ROOT/ghostty " "$FETCH_LOG"
cmp -s "$FIRST" "$SECOND"

probe_local_nightly_helper > "$TMP_DIR/probe-warm.log" 2>&1
grep -Fx 'NIGHTLY_LOCAL_HELPER_HIT=true' "$TMP_DIR/nightly.env"
grep -Fx "ghostty-cli-helper-build=$(git -C "$FIXTURE_ROOT" rev-parse HEAD)" "$TMP_DIR/probe-warm.log"
cmp -s "$FIRST" "$FIXTURE_ROOT/nightly-helper/ghostty"
[[ "$(wc -l < "$FETCH_LOG" | tr -d ' ')" == 1 ]]

: > "$TMP_DIR/nightly.env"
FAKE_LIPO_REJECT=1 probe_local_nightly_helper > "$TMP_DIR/probe-arch.log" 2>&1
[[ ! -s "$TMP_DIR/nightly.env" ]]
FAKE_STRIP_REJECT=1 probe_local_nightly_helper > "$TMP_DIR/probe-strip.log" 2>&1
[[ ! -s "$TMP_DIR/nightly.env" ]]

cached_helper="$(find "$CACHE_DIR" -type f -name ghostty -print -quit)"
[[ -n "$cached_helper" ]]
printf 'tampered\n' >> "$cached_helper"
probe_local_nightly_helper > "$TMP_DIR/probe-tampered.log" 2>&1
[[ ! -s "$TMP_DIR/nightly.env" ]]
[[ "$(wc -l < "$FETCH_LOG" | tr -d ' ')" == 1 ]]
CMUX_ZIG="$FAKE_ZIG" \
CMUX_GHOSTTY_HELPER_CACHE_DIR="$CACHE_DIR" \
  "$FIXTURE_ROOT/scripts/build-ghostty-cli-helper.sh" \
  --target aarch64-macos --output "$FOURTH" >"$TMP_DIR/fourth.log"
grep -q 'Building Ghostty CLI helper' "$TMP_DIR/fourth.log"
cmp -s "$FIRST" "$FOURTH"

CMUX_ZIG="$FAKE_ZIG" \
CMUX_GHOSTTY_HELPER_CACHE_DIR="$CACHE_DIR" \
CMUX_DISABLE_GHOSTTY_HELPER_CACHE=1 \
  "$FIXTURE_ROOT/scripts/build-ghostty-cli-helper.sh" \
  --target aarch64-macos --output "$THIRD" >"$TMP_DIR/third.log"
grep -q 'Building Ghostty CLI helper' "$TMP_DIR/third.log"
cmp -s "$FIRST" "$THIRD"

env -u HOME -u CMUX_GHOSTTY_HELPER_CACHE_DIR \
  CMUX_ZIG="$FAKE_ZIG" \
  "$FIXTURE_ROOT/scripts/build-ghostty-cli-helper.sh" \
  --target aarch64-macos --output "$FIFTH" >"$TMP_DIR/fifth.log"
env -u HOME -u CMUX_GHOSTTY_HELPER_CACHE_DIR \
  CMUX_ZIG="$FAKE_ZIG" \
  "$FIXTURE_ROOT/scripts/build-ghostty-cli-helper.sh" \
  --target aarch64-macos --output "$SIXTH" >"$TMP_DIR/sixth.log"
grep -q 'Building Ghostty CLI helper' "$TMP_DIR/fifth.log"
grep -q 'Building Ghostty CLI helper' "$TMP_DIR/sixth.log"
cmp -s "$FIFTH" "$SIXTH"

# Cache publication is best effort: an IO failure must warn, but keep the build.
mkdir -p "$TMP_DIR/shims"
cat > "$TMP_DIR/shims/mkdir" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *"$BLOCK_CACHE"*) exit 1 ;;
esac
exec /bin/mkdir "$@"
EOF
chmod +x "$TMP_DIR/shims/mkdir"
PATH="$TMP_DIR/shims:$PATH" BLOCK_CACHE="$TMP_DIR/unwritable-cache" \
CMUX_ZIG="$FAKE_ZIG" CMUX_GHOSTTY_HELPER_CACHE_DIR="$TMP_DIR/unwritable-cache" \
  "$FIXTURE_ROOT/scripts/build-ghostty-cli-helper.sh" \
  --target aarch64-macos --output "$TMP_DIR/publication-failed" >"$TMP_DIR/publication-failed.log" 2>&1
grep -q 'warning: unable to publish Ghostty CLI helper cache' "$TMP_DIR/publication-failed.log"
cmp -s "$FIRST" "$TMP_DIR/publication-failed"

# In CI the prefetch is mirror-only (Zig gets a refusing proxy), and a failed one stops the build, named.
: > "$FETCH_LOG"
if CI=true FAKE_ZIG_FETCH_FAIL=1 CMUX_ZIG="$FAKE_ZIG" CMUX_DISABLE_GHOSTTY_HELPER_CACHE=1 \
  "$FIXTURE_ROOT/scripts/build-ghostty-cli-helper.sh" \
  --target aarch64-macos --output "$TMP_DIR/ci-fetch-failed" >"$TMP_DIR/ci-fetch-failed.log" 2>&1; then
  echo "FAIL: a failed CI prefetch must stop the build" >&2; exit 1
fi
grep -q "could not put Ghostty's Zig packages in the cache from the mirror" "$TMP_DIR/ci-fetch-failed.log"
grep -q 'proxy=http://127.0.0.1:9' "$FETCH_LOG"
[[ ! -e "$TMP_DIR/ci-fetch-failed" ]]
# Off CI a failed prefetch warns and the build still runs.
: > "$FETCH_LOG"
env -u CI FAKE_ZIG_FETCH_FAIL=1 CMUX_ZIG="$FAKE_ZIG" CMUX_DISABLE_GHOSTTY_HELPER_CACHE=1 \
  "$FIXTURE_ROOT/scripts/build-ghostty-cli-helper.sh" \
  --target aarch64-macos --output "$TMP_DIR/dev-fetch-failed" >"$TMP_DIR/dev-fetch-failed.log" 2>&1
grep -q 'prefetch failed; the build fetches what it lacks' "$TMP_DIR/dev-fetch-failed.log"
cmp -s "$FIRST" "$TMP_DIR/dev-fetch-failed"

# CMUX_ZIG of another series is a ghostty-next pin meant for ghostty-vt-sys (the live code seed exports
# media_pinned_zig.sh's 0.17 for its cmux-tui client build): the helper warns and finds its own series
# instead of failing the whole reload (seed job 150954081744: "CMUX_ZIG must be zig 0.16.0").
FOREIGN_ZIG="$TMP_DIR/foreign-zig"
printf '#!/usr/bin/env bash\n[[ "${1:-}" == version ]] && { echo 9.9.9; exit 0; }\necho "built with the foreign zig" >&2; exit 1\n' > "$FOREIGN_ZIG"
chmod +x "$FOREIGN_ZIG"
mkdir -p "$TMP_DIR/series-zig"
ln -sf "$FAKE_ZIG" "$TMP_DIR/series-zig/zig"
: > "$FETCH_LOG"
PATH="$TMP_DIR/series-zig:$PATH" CMUX_ZIG="$FOREIGN_ZIG" CMUX_DISABLE_GHOSTTY_HELPER_CACHE=1 \
  "$FIXTURE_ROOT/scripts/build-ghostty-cli-helper.sh" \
  --target aarch64-macos --output "$TMP_DIR/foreign-cmux-zig" >"$TMP_DIR/foreign-cmux-zig.log" 2>&1 \
  || { cat "$TMP_DIR/foreign-cmux-zig.log" >&2; echo "FAIL: a CMUX_ZIG of another series must not stop the build" >&2; exit 1; }
grep -q 'warning: CMUX_ZIG is zig 9.9.9, not' "$TMP_DIR/foreign-cmux-zig.log"
cmp -s "$FIRST" "$TMP_DIR/foreign-cmux-zig"

# Exercise the real universal path twice. Only a fresh pair can be staged for release.
(
  cd "$FIXTURE_ROOT"
  sed 's|/usr/bin/lipo|fixture-lipo|g' scripts/build-ghostty-cli-helper.sh > scripts/universal.sh
  printf '#!/bin/sh\ncp "$2" "$5"\n' > "$TMP_DIR/probe-tools/fixture-lipo"
  chmod +x "$TMP_DIR/probe-tools/fixture-lipo"
  export PATH="$TMP_DIR/probe-tools:$PATH" CMUX_ZIG="$FAKE_ZIG"
  export GITHUB_JOB=build-nightly-ghostty-cli-helper GITHUB_OUTPUT="$TMP_DIR/rc-output"
  export CMUX_GHOSTTY_HELPER_CACHE_DIR="$TMP_DIR/universal-cache"
  bash scripts/universal.sh --universal --output nightly-helper/ghostty > "$TMP_DIR/fresh.log"
  grep -qx fresh_universal=true "$GITHUB_OUTPUT"
  : > "$GITHUB_OUTPUT"
  bash scripts/universal.sh --universal --output nightly-helper/ghostty > "$TMP_DIR/warm.log"
  grep -q 'Reusing cached Ghostty CLI helper' "$TMP_DIR/warm.log"
  [[ ! -s "$GITHUB_OUTPUT" ]]
)

echo "PASS: Ghostty CLI helper cache reuses matching builds, rejects tampering, and disables safely"

python3 "$ROOT_DIR/tests/test_ghostty_cli_helper_cache_failures.py"
