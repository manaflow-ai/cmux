#!/usr/bin/env bash
# launch-tti.sh with --build-first (CMUX_MEASURE_PHASE, controller measure_build_first.go): the build phase builds the
# app, keeps it in the app cache and exits 80 with no Mac held; the measure phase takes the kept app and does not build
# again; unset, one run builds and measures as before. A stand-in repo: a reload.sh that makes an app and counts its
# runs, a console-session.sh that records the --app it was handed, and a ditto stand-in where macOS has none.
set -euo pipefail
# shellcheck source=scripts/cmux-next/tests/lib/git-fixture.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../cmux-next/tests/lib/git-fixture.sh"

src="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/launch-tti.sh"
root="$(mktemp -d)"
git_fixture_trap_exit 'rm -rf "$root"'
repo="$root/repo"
mkdir -p "$repo/scripts/measure" "$repo/scripts/ci/frame-pacing" "$repo/scripts/cmux-next" "$root/bin" \
  "$repo/ghostty/.git" "$repo/ghostty-next/.git" "$repo/GhosttyKit.xcframework"
touch "$repo/GhosttyKit.xcframework/Info.plist"
cp "$src" "$repo/scripts/measure/launch-tti.sh"
cat >"$repo/scripts/reload.sh" <<EOF
#!/usr/bin/env bash
echo build >>"$root/builds"
mkdir -p "$root/dd/cmux DEV ttilaunch.app/Contents"
echo "App path:"
echo "  $root/dd/cmux DEV ttilaunch.app"
EOF
cat >"$repo/scripts/ci/frame-pacing/console-session.sh" <<EOF
#!/usr/bin/env bash
prev=""
for a in "\$@"; do [[ "\$prev" == --app ]] && echo "\$a" >"$root/measured-app"; prev="\$a"; done
echo measured
EOF
printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/scripts/cmux-next/tag_teardown.py"
chmod +x "$repo/scripts/reload.sh" "$repo/scripts/ci/frame-pacing/console-session.sh"
if ! command -v ditto >/dev/null; then
  printf '#!/usr/bin/env bash\nmkdir -p "$(dirname "$2")" && cp -R "$1" "$2"\n' >"$root/bin/ditto"
  chmod +x "$root/bin/ditto"
fi
git_fixture_init "$repo"
git -C "$repo" add -A
git -C "$repo" -c user.email=t@e -c user.name=t commit -q -m fixture
sha="$(git -C "$repo" rev-parse HEAD)"
export PATH="$root/bin:$PATH" CI_SHARED_CACHE_DIR="$root/cache"

run() { # run PHASE ARGS...: prints the script's exit code
  local rc=0
  CMUX_MEASURE_PHASE="$1" bash "$repo/scripts/measure/launch-tti.sh" "${@:2}" >"$root/out.log" 2>&1 || rc=$?
  echo "$rc"
}
fail() { echo "FAIL: $*"; cat "$root/out.log"; exit 1; }
builds() { if [[ -f "$root/builds" ]]; then wc -l <"$root/builds" | tr -d ' '; else echo 0; fi; }

[[ "$(run bogus dmg=build)" == 2 ]] || fail "an unknown phase exits 2"
[[ "$(run build dmg=nightly)" == 80 ]] || fail "a build phase with nothing to build exits 80"
[[ "$(builds)" == 0 ]] || fail "dmg=nightly built"

[[ "$(run build dmg=build)" == 80 ]] || fail "the build phase exits 80"
[[ "$(builds)" == 1 ]] || fail "the build phase builds once"
kept="$root/cache/launch-tti-apps/$sha-bench"
[[ -f "$kept/ok" && -f "$kept/pin" ]] || fail "the app is kept and pinned"
[[ -d "$kept/cmux DEV ttilaunch.app" ]] || fail "the kept app is the built one"
[[ ! -e "$root/measured-app" ]] || fail "the build phase measured"

[[ "$(run measure dmg=build)" == 0 ]] || fail "the measure phase runs"
[[ "$(builds)" == 1 ]] || fail "the measure phase built again"
grep -q "from the app cache" "$root/out.log" || fail "the measure phase names the cache"
app="$(cat "$root/measured-app")"
[[ "$app" == *"/cmux DEV ttilaunch.app" && "$app" != "$root/dd/"* && "$app" != "$root/cache/"* ]] || fail "measured a copy of the kept app, got $app"
[[ ! -e "$app" ]] || fail "the copy is removed at exit"

rm -f "$root/measured-app"
[[ "$(run "" dmg=build)" == 0 ]] || fail "unset runs as before"
[[ "$(builds)" == 2 ]] || fail "unset builds"
[[ "$(cat "$root/measured-app")" == "$root/dd/cmux DEV ttilaunch.app" ]] || fail "unset measures the built app"

rm -rf "$root/cache"
[[ "$(run measure dmg=build)" == 0 ]] || fail "a measure phase with no kept app builds"
[[ "$(builds)" == 3 ]] || fail "the cache miss builds under the hold"
echo "PASS launch-tti-phase"
