#!/usr/bin/env bash
# cmux-next-steps/cmux-scheme-compile-compile-the-cmux-scheme.sh: off the kept glaeda cache, the Debug compile's
# throwaway RUNNER_TEMP DerivedData keeps only Build/Products and Logs once its checks pass, so the DEV Release
# compile later in the same job does not stack a second ~13 GiB tree on it. The kept glaeda cache is left whole.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
repo="$TMP/repo"
mkdir -p "$repo/scripts/cmux-next"
ln -s "$ROOT/scripts/ci" "$repo/scripts/ci"
# The compile stub lays out a DerivedData the way xcodebuild does.
cat > "$repo/scripts/cmux-next/check-cmux-scheme-compile.sh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
dd=$1
mkdir -p "$dd/Build/Products/Debug/cmux DEV.app/Contents/MacOS" "$dd/Build/Intermediates.noindex/x.build" \
  "$dd/SourcePackages/checkouts/pkg" "$dd/ModuleCache.noindex/m" "$dd/Index.noindex/DataStore" "$dd/Logs/Build"
echo bin > "$dd/Build/Products/Debug/cmux DEV.app/Contents/MacOS/cmux DEV"
echo o > "$dd/Build/Intermediates.noindex/x.build/a.o"
echo s > "$dd/SourcePackages/checkouts/pkg/Package.swift"
echo m > "$dd/ModuleCache.noindex/m/a.pcm"
echo log > "$dd/Logs/Build/a.xcactivitylog"
echo info > "$dd/info.plist"
STUB
cat > "$repo/scripts/cmux-next/check-app-personalities.sh" <<'STUB'
#!/usr/bin/env bash
[[ -f "$1/Contents/MacOS/cmux DEV" ]] || { echo "no app at $1" >&2; exit 1; }
[[ -d "$(dirname "$1")/../../Intermediates.noindex" ]] || { echo "trimmed before the checks" >&2; exit 1; }
STUB
chmod +x "$repo/scripts/cmux-next/"*.sh
step="$ROOT/scripts/ci/cmux-next-steps/cmux-scheme-compile-compile-the-cmux-scheme.sh"

# A mac-std or cv2 runner: the throwaway RUNNER_TEMP tree.
export RUNNER_TEMP="$TMP/temp" GITHUB_ENV="$TMP/env" CMUX_NEXT_RUNNER=mac-std RUNNER_NAME=jit-runner-test HOME="$TMP/home"
mkdir -p "$RUNNER_TEMP" "$HOME"; : > "$GITHUB_ENV"
(cd "$repo" && bash -e "$step") > "$TMP/out" 2>&1 || { cat "$TMP/out" >&2; fail "step failed"; }
dd="$RUNNER_TEMP/cmux-scheme-compile"
grep -qx "CMUX_NEXT_DERIVED_DATA=$dd" "$GITHUB_ENV" || fail "CMUX_NEXT_DERIVED_DATA not set to $dd"
[[ -f "$dd/Build/Products/Debug/cmux DEV.app/Contents/MacOS/cmux DEV" ]] || fail "the Debug app later steps read was removed"
[[ -f "$dd/Logs/Build/a.xcactivitylog" ]] || fail "the build logs were removed"
for gone in Build/Intermediates.noindex SourcePackages ModuleCache.noindex Index.noindex info.plist; do
  [[ ! -e "$dd/$gone" ]] || fail "$gone kept: the DEV Release compile stacks a second tree on a ~14 GiB one"
done

# A glaeda runner: the kept per-runner cache is reused by the next build and stays whole.
export CMUX_NEXT_RUNNER=glaeda-test RUNNER_NAME=glaeda-r1
: > "$GITHUB_ENV"
(cd "$repo" && bash -e "$step") > "$TMP/out" 2>&1 || { cat "$TMP/out" >&2; fail "glaeda step failed"; }
kept="$HOME/Library/Caches/cmux-next-ci/cmux-scheme/glaeda-r1"
[[ -d "$kept/Build/Intermediates.noindex" ]] || fail "the kept glaeda cache was trimmed: the next build goes cold"
[[ -d "$kept/SourcePackages" ]] || fail "the kept glaeda cache lost its packages"

# A tree with no products (a failed compile) is left alone, not an error.
mkdir -p "$TMP/noprod/Build/Intermediates.noindex"
bash "$ROOT/scripts/ci/trim-scheme-derived-data.sh" "$TMP/noprod" > /dev/null || fail "no-products tree failed"
[[ -d "$TMP/noprod/Build/Intermediates.noindex" ]] || fail "a tree with no products was trimmed"
echo "ok: trim-scheme-derived-data (3 cases)"
