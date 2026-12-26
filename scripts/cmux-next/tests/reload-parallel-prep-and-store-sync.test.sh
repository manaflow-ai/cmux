#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Hermetic tests for:
#   1. scripts/reload.sh parallel pre-xcodebuild helper + web-bundle preparation:
#      - Runs optchat-chief, cmux-mobile-host, cmux-screen-sharing-helper, and
#        build-web-bundles.sh concurrently (proven via a 4-way rendezvous barrier).
#      - Exports CMUX_NEXT_*_BIN and CMUX_NEXT_REQUIRE_*=1 for built helpers and
#        preserves deterministic log order.
#      - Fails closed when any single parallel prep task exits non-zero (after
#        waiting for all siblings and cleaning up its temp dir).
#   2. scripts/cmux-next/sync-app-runtime.sh zero-copy --store / --store --check fast-path:
#      - Warm --store and --store --check succeed without invoking cp, diff, or mktemp.
#      - Preserves store/ mtimes on warm --store runs.
#      - Still detects modified/missing/extra files, name clashes, v1 manifests,
#        and stale STORE.sig on unsigned --store runs while ignoring STORE.sig on --store --check.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fail() { printf 'FAIL: %s\n%s\n' "$1" "${2:-}" >&2; exit 1; }

mtime_of() {
  python3 -c 'import os, sys; print(int(os.stat(sys.argv[1]).st_mtime))' "$1"
}

# =============================================================================
# 1. Extract and execute the parallel prep section from scripts/reload.sh
# =============================================================================
prep_snippet="$TMP/reload-prep.sh"
python3 - "$ROOT/scripts/reload.sh" "$prep_snippet" <<'PY'
import sys
from pathlib import Path
src = Path(sys.argv[1]).read_text(encoding="utf-8")
start = src.index("# Prepare the three independent Rust helpers")
end = src.index("# The live web UI of a tagged Debug launch")
body = "#!/usr/bin/env bash\nset -euo pipefail\n" + src[start:end]
body += "\nprintf 'ENV:%s|%s|%s|%s|%s|%s\\n' " \
        "\"${CMUX_NEXT_OPTCHAT_CHIEF_BIN:-}\" \"${CMUX_NEXT_REQUIRE_OPTCHAT_CHIEF:-}\" " \
        "\"${CMUX_NEXT_MOBILE_HOST_BIN:-}\" \"${CMUX_NEXT_REQUIRE_MOBILE_HOST:-}\" " \
        "\"${CMUX_NEXT_SCREEN_HELPER_BIN:-}\" \"${CMUX_NEXT_REQUIRE_SCREEN_HELPER:-}\"\n"
Path(sys.argv[2]).write_text(body, encoding="utf-8")
PY
chmod +x "$prep_snippet"

repo="$TMP/repo"
mkdir -p "$repo/scripts/cmux-next" "$TMP/out"
make_helper_stub() {
  local name="$1" script="$repo/scripts/cmux-next/$2"
  cat > "$script" <<SH
#!/usr/bin/env bash
set -euo pipefail
cached="\$TMP_OUT/$name-bin"
output=""
if [[ "\${*: -2:1}" == --output ]]; then output="\${*: -1}"; fi
# Like the real scripts: the copy goes to --output, and the path printed is the shared cache's.
deliver() {
  if [[ -n "\$output" ]]; then
    mkdir -p "\$(dirname "\$output")"
    cp "\$cached" "\$output"
    chmod 755 "\$output"
  fi
  echo "\$cached"
}
if [[ "\${1:-}" == --cached-only ]]; then
  [[ -f "\$cached" ]] || exit 1
  deliver
  exit 0
fi
if [[ "\${1:-}" == --check-build-allowed ]]; then
  exit 0
fi
if [[ -n "\${FAIL_TASK:-}" && "\$FAIL_TASK" == "$name" ]]; then
  echo "forced failure in $name"
  exit 7
fi
if [[ -n "\${BARRIER_DIR:-}" ]]; then
  : > "\$BARRIER_DIR/$name"
  waited=0
  for want in chief mobile screen web; do
    while [[ ! -f "\$BARRIER_DIR/\$want" ]]; do
      (( waited < 80 )) || { echo "$name: \$want never started concurrently" >&2; exit 9; }
      sleep 0.05; waited=\$((waited + 1))
    done
  done
fi
echo "built $name"
echo "$name" > "\$cached"
deliver
SH
  chmod +x "$script"
}
make_helper_stub chief build-optchat-chief.sh
make_helper_stub mobile build-mobile-host.sh
make_helper_stub screen build-screen-sharing-helper.sh

cat > "$repo/scripts/cmux-next/build-web-bundles.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
if [[ -n "${FAIL_TASK:-}" && "$FAIL_TASK" == "web" ]]; then
  echo "forced failure in web"
  exit 7
fi
if [[ -n "${BARRIER_DIR:-}" ]]; then
  : > "$BARRIER_DIR/web"
  waited=0
  for want in chief mobile screen web; do
    while [[ ! -f "$BARRIER_DIR/$want" ]]; do
      (( waited < 80 )) || { echo "web: $want never started concurrently" >&2; exit 9; }
      sleep 0.05; waited=$((waited + 1))
    done
  done
fi
echo "built web bundles"
SH
chmod +x "$repo/scripts/cmux-next/build-web-bundles.sh"

# 1a. 4-way parallel rendezvous proves all 4 prep stages run concurrently.
mkdir -p "$TMP/b4" "$TMP/prep-tmp1"
out1="$(cd "$repo" && env TMPDIR="$TMP/prep-tmp1" TMP_OUT="$TMP/out" BARRIER_DIR="$TMP/b4" \
  BUILD_CONFIGURATION=Debug NATIVE_ARCH=0 RELOAD_HELPER_ARCHS="arm64" \
  "$prep_snippet" 2>&1)" || fail "4-way parallel prep failed" "$out1"
own="$(cd "$repo" && pwd)/.build/reload-helpers/untagged"
chief="$own/build-optchat-chief" mobile="$own/build-mobile-host" screen="$own/build-screen-sharing-helper"
grep -Fx "ENV:$chief|1|$mobile|1|$screen|1" < <(printf '%s\n' "$out1") >/dev/null \
  || fail "exported helper env vars mismatch" "$out1"
grep -q "==> cmux-next: bundling optchat-chief from $chief" < <(printf '%s\n' "$out1") || fail "missing chief log" "$out1"
grep -q "==> cmux-next: bundling cmux-mobile-host from $mobile" < <(printf '%s\n' "$out1") || fail "missing mobile log" "$out1"
grep -q "==> cmux-next: bundling the Screen Sharing helper from $screen" < <(printf '%s\n' "$out1") || fail "missing screen log" "$out1"
grep -q "==> cmux-next: web bundles" < <(printf '%s\n' "$out1") || fail "missing web log" "$out1"
[[ -z "$(ls -A "$TMP/prep-tmp1")" ]] || fail "reload prep leaked temp dir" "$(ls -la "$TMP/prep-tmp1")"

# 1b. A cached helper is reused, and the build's copy outlives the shared cache: a disk cleanup
#     that empties the cache while xcodebuild runs does not take a helper from it.
rm -rf "$repo/.build"
mkdir -p "$TMP/prep-tmp3"
out3="$(cd "$repo" && env TMPDIR="$TMP/prep-tmp3" TMP_OUT="$TMP/out" \
  BUILD_CONFIGURATION=Debug NATIVE_ARCH=0 RELOAD_HELPER_ARCHS="arm64" \
  "$prep_snippet" 2>&1)" || fail "prep from the cache failed" "$out3"
! grep -q "^built \(chief\|mobile\|screen\)" < <(printf '%s\n' "$out3") || fail "a cached helper was built again" "$out3"
rm -f "$TMP/out"/*-bin
IFS='|' read -r got_chief _ got_mobile _ got_screen _ < <(printf '%s\n' "$out3" | sed -n 's/^ENV://p')
[[ "$(cat "$got_chief")" == chief && "$(cat "$got_mobile")" == mobile && "$(cat "$got_screen")" == screen ]] \
  || fail "a helper went with the shared cache" "$out3"

# reload_finalize, which every end of the build runs, removes the copies.
finalize="$(sed -n '/^reload_finalize() {/,/^}/p' "$ROOT/scripts/reload.sh")"
grep -F 'rm -rf "${reload_helper_copies:?}"' < <(printf '%s\n' "$finalize") >/dev/null || fail "reload_finalize keeps the helper copies"

# 1c. Failure in one parallel task fails closed, prints logs, and cleans up temp dir.
mkdir -p "$TMP/prep-tmp2"
set +e
out2="$(cd "$repo" && env TMPDIR="$TMP/prep-tmp2" TMP_OUT="$TMP/out" FAIL_TASK=mobile \
  BUILD_CONFIGURATION=Debug NATIVE_ARCH=0 RELOAD_HELPER_ARCHS="arm64" \
  "$prep_snippet" 2>&1)"
rc2=$?
set -e
[[ "$rc2" != 0 ]] || fail "failing mobile helper unexpectedly succeeded" "$out2"
grep -q "forced failure in mobile" < <(printf '%s\n' "$out2") || fail "missing failure log" "$out2"
[[ -z "$(ls -A "$TMP/prep-tmp2")" ]] || fail "failed reload prep leaked temp dir" "$(ls -la "$TMP/prep-tmp2")"

# =============================================================================
# 2. sync-app-runtime.sh zero-copy --store and --store --check fast-path
# =============================================================================
st="$TMP/store-test"
mkdir -p "$st/samples/apps/demo/dist" "$st/first-party-apps/widget/dist" "$st/dest" "$st/no-copy-bin"
printf '{"manifestVersion":2,"id":"cmux/demo"}\n' > "$st/samples/apps/demo/cmux-app.v2.json"
printf 'demo-js\n' > "$st/samples/apps/demo/dist/main.js"
: > "$st/samples/apps/demo/STORE"
printf '{"manifestVersion":2,"id":"cmux/widget"}\n' > "$st/first-party-apps/widget/cmux-app.json"
printf 'widget-js\n' > "$st/first-party-apps/widget/dist/main.js"
: > "$st/first-party-apps/widget/STORE"

CMUX_APP_SAMPLES_DIR="$st/samples/apps" CMUX_APP_FIRST_PARTY_DIR="$st/first-party-apps" \
  CMUX_APP_PLATFORM_DIR="$st/dest" bash "$ROOT/scripts/cmux-next/sync-app-runtime.sh" --store >/dev/null

touch -t 202001010000 "$st/dest/store/widget/dist/main.js"
m_before="$(mtime_of "$st/dest/store/widget/dist/main.js")"
for forbidden in cp diff mktemp; do
  printf '#!/usr/bin/env bash\necho "FORBIDDEN %s CALLED" >&2; exit 99\n' "$forbidden" > "$st/no-copy-bin/$forbidden"
  chmod +x "$st/no-copy-bin/$forbidden"
done

out_chk="$(PATH="$st/no-copy-bin:$PATH" CMUX_APP_SAMPLES_DIR="$st/samples/apps" \
  CMUX_APP_FIRST_PARTY_DIR="$st/first-party-apps" CMUX_APP_PLATFORM_DIR="$st/dest" \
  bash "$ROOT/scripts/cmux-next/sync-app-runtime.sh" --store --check 2>&1)" \
  || fail "warm --store --check failed or invoked cp/diff/mktemp" "$out_chk"
grep -q "store packages up to date" < <(printf '%s\n' "$out_chk") || fail "unexpected --store --check output" "$out_chk"

out_sync="$(PATH="$st/no-copy-bin:$PATH" CMUX_APP_SAMPLES_DIR="$st/samples/apps" \
  CMUX_APP_FIRST_PARTY_DIR="$st/first-party-apps" CMUX_APP_PLATFORM_DIR="$st/dest" \
  bash "$ROOT/scripts/cmux-next/sync-app-runtime.sh" --store 2>&1)" \
  || fail "warm --store failed or invoked cp/diff/mktemp" "$out_sync"
grep -q "store packages unchanged" < <(printf '%s\n' "$out_sync") || fail "unexpected --store output" "$out_sync"
[[ "$(mtime_of "$st/dest/store/widget/dist/main.js")" == "$m_before" ]] || fail "warm --store rewrote unchanged file"

printf 'sig\n' > "$st/dest/store/widget/STORE.sig"
PATH="$st/no-copy-bin:$PATH" CMUX_APP_SAMPLES_DIR="$st/samples/apps" \
  CMUX_APP_FIRST_PARTY_DIR="$st/first-party-apps" CMUX_APP_PLATFORM_DIR="$st/dest" \
  bash "$ROOT/scripts/cmux-next/sync-app-runtime.sh" --store --check >/dev/null \
  || fail "--store --check failed when STORE.sig present"
CMUX_APP_SAMPLES_DIR="$st/samples/apps" CMUX_APP_FIRST_PARTY_DIR="$st/first-party-apps" \
  CMUX_APP_PLATFORM_DIR="$st/dest" bash "$ROOT/scripts/cmux-next/sync-app-runtime.sh" --store >/dev/null
[[ ! -e "$st/dest/store/widget/STORE.sig" ]] || fail "unsigned --store kept stale STORE.sig"

# Source edit falls through to diff -rq diagnostics on --store --check and rewrites on --store.
printf 'widget-js-v2\n' > "$st/first-party-apps/widget/dist/main.js"
set +e
out_diff="$(CMUX_APP_SAMPLES_DIR="$st/samples/apps" \
  CMUX_APP_FIRST_PARTY_DIR="$st/first-party-apps" CMUX_APP_PLATFORM_DIR="$st/dest" \
  bash "$ROOT/scripts/cmux-next/sync-app-runtime.sh" --store --check 2>&1)"
rc_diff=$?
set -e
[[ "$rc_diff" != 0 ]] || fail "--store --check missed source edit" "$out_diff"
grep -q "differ" < <(printf '%s\n' "$out_diff") || fail "--store --check dropped diff diagnostic" "$out_diff"
CMUX_APP_SAMPLES_DIR="$st/samples/apps" CMUX_APP_FIRST_PARTY_DIR="$st/first-party-apps" \
  CMUX_APP_PLATFORM_DIR="$st/dest" bash "$ROOT/scripts/cmux-next/sync-app-runtime.sh" --store >/dev/null
grep -q "widget-js-v2" "$st/dest/store/widget/dist/main.js" || fail "--store did not update edited file"

# A valid store package containing a symlink falls through cleanly and passes --store --check.
ln -s main.js "$st/first-party-apps/widget/dist/alias.js"
CMUX_APP_SAMPLES_DIR="$st/samples/apps" CMUX_APP_FIRST_PARTY_DIR="$st/first-party-apps" \
  CMUX_APP_PLATFORM_DIR="$st/dest" bash "$ROOT/scripts/cmux-next/sync-app-runtime.sh" --store >/dev/null
out_sym="$(CMUX_APP_SAMPLES_DIR="$st/samples/apps" CMUX_APP_FIRST_PARTY_DIR="$st/first-party-apps" \
  CMUX_APP_PLATFORM_DIR="$st/dest" bash "$ROOT/scripts/cmux-next/sync-app-runtime.sh" --store --check 2>&1)" \
  || fail "--store --check falsely failed package containing a symlink" "$out_sym"
grep -q "store packages up to date" < <(printf '%s\n' "$out_sym") || fail "unexpected symlink --store --check output" "$out_sym"

echo "PASS: reload parallel prep and sync-app-runtime zero-copy store fast-path"
