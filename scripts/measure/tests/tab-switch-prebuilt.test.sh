#!/usr/bin/env bash
# A downloaded tagged bundle skips app build and CEF credentials in tab-switch and sidebar-stress. Never launches an app.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../../cmux-next/tests/lib/git-fixture.sh"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/tab-switch-prebuilt.XXXXXX")"
git_fixture_trap_exit 'rm -rf -- "$tmp"'
repo="$tmp/repo"
app="$tmp/cmux DEV tab rerender.app"
staged_zip="$tmp/staged-tab-switch.zip"
sha=0123456789abcdef0123456789abcdef01234567
job=0123456789abcdef01234567
mkdir -p "$repo/scripts/measure" "$repo/scripts/cmux-next" "$tmp/bin" "$tmp/home" "$app/Contents/MacOS"
cp "$here/../tab-switch.sh" "$repo/scripts/measure/tab-switch.sh"
cp "$here/../sidebar-stress.sh" "$repo/scripts/measure/sidebar-stress.sh"
cp "$here/../../cmux-next/bench_launch.py" "$repo/scripts/cmux-next/bench_launch.py"
# tab-switch.sh sources it (#66919, measure_remove_scratch).
cp "$here/../remove-scratch.sh" "$repo/scripts/measure/remove-scratch.sh"
git_fixture_init "$repo"
git -C "$repo" -c user.name=Fixture -c user.email=fixture@example.invalid commit -qm fixture --allow-empty
python3 - "$app" "$sha" <<'PY'
import pathlib, plistlib, sys
app = pathlib.Path(sys.argv[1])
with (app / 'Contents/Info.plist').open('wb') as handle:
    plistlib.dump({'CFBundleIdentifier': 'com.cmuxterm.app.debug.tab-rerender-865',
                  'CFBundleExecutable': 'cmux', 'CMUXCommit': sys.argv[2],
                  'CMUXCommitDirty': False}, handle)
(app / 'Contents/MacOS/cmux').write_text('#!/bin/sh\necho APP_MUST_NOT_LAUNCH >&2\nexit 98\n')
(app / 'Contents/MacOS/cmux').chmod(0o755)
PY
printf 'verified managed input' > "$staged_zip"
# Stop frames_main immediately after selection, before any preflight, tools compile or app launch.
cat > "$tmp/bin/mktemp" <<'SH'
#!/usr/bin/env bash
echo PAST_PREBUILT_SELECTION >&2
exit 97
SH
chmod +x "$tmp/bin/mktemp"

(
  cd "$repo"
  source scripts/measure/tab-switch.sh
  require_cef_read_credentials() { echo UNEXPECTED_CREDENTIAL_CHECK >&2; exit 91; }
  require_submodule_refs() { echo UNEXPECTED_SUBMODULE_FETCH >&2; exit 91; }
  tsw_build_app() { echo UNEXPECTED_APP_BUILD >&2; exit 91; }
  tsw_step() { echo UNEXPECTED_BUILD_STEP >&2; exit 91; }
  curl() { echo UNEXPECTED_DOWNLOAD >&2; exit 91; }
  app_under_test "$sha" bench "" "$tmp/unused" "$repo" tabswitch TSW "$app"
  [[ ${#APP_ARGS[@]} == 2 && ${APP_ARGS[0]} == --app && ${APP_ARGS[1]} == "$app" ]]
  [[ "$APP_LABEL" == "prebuilt $sha" ]]
)
echo 'ok   prebuilt selection preserves spaced path and actual commit without building'

check() { # NAME EXIT TEXT ARGS...
  local name="$1" want="$2" text="$3" out rc
  shift 3
  set +e
  out="$(cd "$repo" && env -i PATH="$tmp/bin:$PATH" HOME="$tmp/home" TSW_ACCOUNT_HOME="$tmp/home" \
    bash scripts/measure/tab-switch.sh "$@" 2>&1)"
  rc=$?
  set -e
  if [[ "$rc" != "$want" || "$out" != *"$text"* || "$out" == *APP_MUST_NOT_LAUNCH* ]]; then
    echo "FAIL $name: exit $rc, expected $want; $out" >&2
    exit 1
  fi
  echo "ok   $name"
}
staged_check() {
  local name="$1" want="$2" text="$3" out rc staged_path="${STAGED_TEST_PATH:-$staged_zip}"
  shift 3
  set +e
  out="$(
    exec 2>&1
    cd "$repo"
    env -i PATH="$tmp/bin:$PATH" HOME="$tmp/home" TSW_ACCOUNT_HOME="$tmp/home" TMPDIR="$tmp/staged-scratch" \
      CMUX_CI_TAB_SWITCH_APP="$staged_path" STAGED_APP_SOURCE="$app" bash -s -- "$@" <<'SH'
set -euo pipefail
source scripts/measure/tab-switch.sh
mktemp() { command /usr/bin/mktemp -d "$TMPDIR/owned.XXXXXX"; }
chmod() {
  if [[ "$1" == 0755 ]]; then
    echo PAST_STAGED_SELECTION
    exit 97
  fi
  command chmod "$@"
}
frames_main "$@"
SH
  )"
  rc=$?
  set -e
  [[ "$rc" == "$want" && "$out" == *"$text"* && "$out" != *CMUX_CI_MUST_NOT_RUN* ]] || {
    echo "FAIL staged $name: exit $rc, expected $want; $out" >&2
    exit 1
  }
  echo "ok   $name"
}
mkdir -p "$tmp/staged-scratch"
cat > "$tmp/bin/cmux-ci" <<'SH'
#!/usr/bin/env bash
echo CMUX_CI_MUST_NOT_RUN >&2
exit 96
SH
cat > "$tmp/bin/ditto" <<'PY_DITTO_STAGED'
#!/usr/bin/env python3
import os, pathlib, shutil, sys
destination = pathlib.Path(sys.argv[-1])
shutil.copytree(os.environ['STAGED_APP_SOURCE'], destination / 'cmux DEV staged.app')
PY_DITTO_STAGED
chmod +x "$tmp/bin/cmux-ci"
chmod +x "$tmp/bin/ditto"
staged_check 'worker app is selected before local build' 97 PAST_STAGED_SELECTION "build=$sha"
staged_check 'worker app wins over artifact CLI fallback' 97 PAST_STAGED_SELECTION "artifact-job=$job" "build=$sha"
staged_check 'worker app keeps exact build identity validation' 3 'does not match build=' build=ffffffffffffffffffffffffffffffffffffffff
staged_check 'worker app requires an explicit full build SHA' 2 'requires build=<full SHA>'
staged_check 'worker app rejects conflicting explicit app' 2 'excludes app=/dmg=' "build=$sha" "app=$app"
STAGED_TEST_PATH="$tmp/missing-staged-tab-switch.zip" staged_check 'worker staging must be readable' 3 'app archive does not exist' "build=$sha"

check 'app= first enters frame mode without credentials' 97 PAST_PREBUILT_SELECTION "app=$app" "build=$sha"
check 'app= defaults report bundle commit without feed download' 97 "TSW prebuilt $sha" "app=$app"
check 'wrong exact build cannot fall back to native build' 3 'does not match build=' "app=$app" build=ffffffffffffffffffffffffffffffffffffffff
check 'missing app cannot fall back to native build' 3 'prebuilt app does not exist' "app=$tmp/missing.app" "build=$sha"
check 'empty app is invalid rather than a build request' 2 'app= takes a bundle path' app= "build=$sha"
check 'app and DMG cannot silently select different inputs' 3 'mutually exclusive' "app=$app" dmg=https://example.invalid/app.dmg
# a-x, not -x: a bare -x keeps the bits the umask masks (guards runs under umask 027: rw-r--r-x stays).
chmod a-x "$app/Contents/MacOS/cmux"
check 'missing executable fails before platform work' 3 'executable is missing' "app=$app"
chmod a+x "$app/Contents/MacOS/cmux"
python3 - "$app/Contents/Info.plist" <<'PY'
import plistlib, sys
with open(sys.argv[1], 'rb') as handle:
    info = plistlib.load(handle)
info['CFBundleIdentifier'] = 'com.cmuxterm.app'
with open(sys.argv[1], 'wb') as handle:
    plistlib.dump(info, handle)
PY
check 'person bundle is not accepted as a dedicated test tag' 3 'dedicated tagged DEV bundle' "app=$app"
# Managed jobs never select a feed or compile path, including malformed and failed receipts.
check 'artifact job needs full ID' 2 'full job ID' artifact-job=short "build=$sha"
check 'artifact job needs explicit exact head' 2 'requires build=<full SHA>' "artifact-job=$job"
check 'artifact and local app are exclusive' 2 'excludes app=/dmg=' "artifact-job=$job" "build=$sha" "app=$app"
check 'artifact and DMG are exclusive' 2 'excludes app=/dmg=' "artifact-job=$job" "build=$sha" dmg=https://example.invalid/app.dmg
check 'managed selection skips credentials' 97 PAST_PREBUILT_SELECTION "artifact-job=$job" "build=$sha"

cat > "$tmp/bin/cmux-ci" <<'PY_CI'
#!/usr/bin/env python3
import hashlib, json, os, pathlib, sys
mode = os.environ['ARTIFACT_CASE']
with open(os.environ['ARTIFACT_CALLS'], 'a') as log:
    log.write(sys.argv[1] + '\n')
if sys.argv[1] == 'status':
    row = dict(id=sys.argv[2], kind='cmux', state='done', ref=os.environ['ARTIFACT_SHA'],
               artifact='sha256:' + hashlib.sha256(b'managed app zip').hexdigest())
    if mode in ('queued', 'running', 'failed', 'cancelled'):
        row['state'] = mode
    if mode == 'wrong-job': row['id'] = '0' * 24
    if mode == 'wrong-kind': row['kind'] = 'ci-step'
    if mode == 'wrong-ref': row['ref'] = 'f' * 40
    if mode == 'no-artifact': row.pop('artifact')
    print(json.dumps(row))
elif sys.argv[1] == 'artifact':
    if mode == 'download-failed': sys.exit(19)
    pathlib.Path(sys.argv[3]).write_bytes(b'wrong bytes' if mode == 'wrong-digest' else b'managed app zip')
else:
    sys.exit('unexpected cmux-ci call')
PY_CI
cat > "$tmp/bin/ditto" <<'PY_DITTO'
#!/usr/bin/env python3
import os, pathlib, plistlib, shutil, sys
mode = os.environ['ARTIFACT_CASE']
dest = pathlib.Path(sys.argv[-1])
if mode == 'extract-failed': sys.exit(18)
if mode == 'no-app': sys.exit(0)
app = dest / 'cmux DEV artifact.app'
shutil.copytree(os.environ['ARTIFACT_APP_FIXTURE'], app)
with (app / 'Contents/Info.plist').open('rb') as handle: info = plistlib.load(handle)
info['CFBundleIdentifier'] = 'com.cmuxterm.app.debug.test'
if mode == 'dirty': info['CMUXCommitDirty'] = True
if mode == 'wrong-app-head': info['CMUXCommit'] = 'e' * 40
if mode == 'nightly': info['CFBundleIdentifier'] = 'com.cmuxterm.app'
with (app / 'Contents/Info.plist').open('wb') as handle: plistlib.dump(info, handle)
if mode == 'two-apps': shutil.copytree(app, dest / 'second.app')
PY_DITTO
chmod +x "$tmp/bin/cmux-ci" "$tmp/bin/ditto"
artifact_check() {
  local mode="$1" want="$2" message="$3" expected_calls="$4" got rc
  : > "$tmp/artifact-calls"
  set +e
  got="$(
    exec 2>&1
    cd "$repo"
    export PATH="$tmp/bin:$PATH" ARTIFACT_CASE="$mode" ARTIFACT_SHA="$sha"
    export ARTIFACT_CALLS="$tmp/artifact-calls" ARTIFACT_APP_FIXTURE="$app" ARTIFACT_TEST_ROOT="$tmp"
    source scripts/measure/tab-switch.sh
    # The real temporary directory is owned by this runner and its EXIT trap.
    mktemp() { command /usr/bin/mktemp -d "$ARTIFACT_TEST_ROOT/managed.XXXXXX"; }
    # Stop after provenance validation, before any platform probes, preflight or launch.
    chmod() { if [[ "$1" == 0755 ]]; then echo PAST_ARTIFACT_SELECTION; exit 97; fi; command chmod "$@"; }
    require_cef_read_credentials() { echo UNEXPECTED_CREDENTIAL_CHECK; exit 91; }
    tsw_build_app() { echo UNEXPECTED_APP_BUILD; exit 91; }
    frames_main "artifact-job=$job" "build=$sha" load=idle
  )"
  rc=$?
  set -e
  [[ "$rc" == "$want" && "$got" == *"$message"* ]] || { echo "FAIL artifact $mode: $rc: $got"; exit 1; }
  [[ "$(tr '\n' ',' < "$tmp/artifact-calls")" == "$expected_calls" ]] || { echo "FAIL unexpected artifact calls: $mode"; exit 1; }
  [[ -z "$(command /usr/bin/find "$tmp" -maxdepth 1 -name 'managed.*' -print)" ]] || { echo "FAIL owned temp leaked: $mode"; exit 1; }
  echo "ok   managed artifact $mode; owned temp cleaned"
}
artifact_check success 97 PAST_ARTIFACT_SELECTION status,artifact,
for state in queued running failed cancelled wrong-job wrong-kind wrong-ref; do
  artifact_check "$state" 3 'completed cmux build' status,
done
artifact_check no-artifact 3 'no SHA256 app artifact' status,
artifact_check download-failed 3 'non-zero exit status 19' status,artifact,
artifact_check wrong-digest 3 'does not match the build receipt' status,artifact,
artifact_check extract-failed 3 'non-zero exit status 18' status,artifact,
artifact_check no-app 3 'exactly one app bundle' status,artifact,
artifact_check two-apps 3 'exactly one app bundle' status,artifact,
artifact_check dirty 3 'clean full CMUXCommit' status,artifact,
artifact_check wrong-app-head 3 'does not match build=' status,artifact,
artifact_check nightly 3 'dedicated tagged DEV bundle' status,artifact,

# Exercise the sidebar wrapper with the same managed receipts and the real tag parser.
cat > "$repo/scripts/cmux-next/sidebar-stress-profiles.py" <<'PY_PROFILES'
import pathlib, sys
assert sys.argv[1::2] == ['--tag', '--app', '--out', '--json', '--tickers']
tag, app, out, report, tickers = sys.argv[2::2]
assert tag == 'artifact'
assert pathlib.Path(app) == pathlib.Path(out).resolve() / 'managed-app/cmux DEV artifact.app'
assert pathlib.Path(report).name == 'sidebar-stress.json'
assert tickers == '10'
print('SIDEBAR_PROFILES')
PY_PROFILES
mkdir "$tmp/sidebar-scratch"
sidebar_check() {
  local mode="$1" want="$2" message="$3" expected_calls="$4" got rc
  shift 4
  : > "$tmp/artifact-calls"
  set +e
  got="$(
    exec 2>&1
    cd "$repo"
    export PATH="$tmp/bin:$PATH" TMPDIR="$tmp/sidebar-scratch" ARTIFACT_CASE="$mode" ARTIFACT_SHA="$sha"
    export ARTIFACT_CALLS="$tmp/artifact-calls" ARTIFACT_APP_FIXTURE="$app"
    mktemp() { command /usr/bin/mktemp -d "$TMPDIR/owned.XXXXXX"; }
    git() {
      if [[ "$1" == submodule ]]; then echo UNEXPECTED_SUBMODULE_FETCH; exit 91; fi
      command git "$@"
    }
    export -f mktemp git
    bash scripts/measure/sidebar-stress.sh "$@"
  )"
  rc=$?
  set -e
  [[ "$rc" == "$want" && "$got" == *"$message"* ]] || { echo "FAIL sidebar $mode: $rc: $got"; exit 1; }
  [[ "$(tr '\n' ',' < "$tmp/artifact-calls")" == "$expected_calls" ]] || { echo "FAIL sidebar artifact calls"; exit 1; }
  [[ -z "$(ls -A "$tmp/sidebar-scratch")" ]] || { echo "FAIL sidebar temp leaked"; exit 1; }
  echo "ok   sidebar artifact $mode; owned temp cleaned"
}
sidebar_check success 0 SIDEBAR_PROFILES status,artifact, "artifact-job=$job" "build=$sha" --tickers 10
sidebar_check wrong-digest 3 'does not match the build receipt' status,artifact, "artifact-job=$job" "build=$sha"
sidebar_check wrong-app-head 3 'does not match build=' status,artifact, "artifact-job=$job" "build=$sha"
sidebar_check missing-build 2 'must be supplied together' '' "artifact-job=$job"
sidebar_check override-app 2 '--app is set by the managed artifact run' '' "artifact-job=$job" "build=$sha" "--app=$app"
echo 'tab-switch-prebuilt: passed'
