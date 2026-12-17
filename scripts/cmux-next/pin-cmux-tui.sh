#!/usr/bin/env bash
# Fetch the hosted macOS arm64 cmux-tui that the cmux-next app bundles.
#
# Two modes. Every app build bundles the cmux-tui of its own tree: dogfood,
# tagged and fleet builds fetch it (tree mode), nightly and RC builds install
# the newest published tree and build the app at that commit
# (resolve-newest-published), and release builds install their own commit's
# tree (resolve-exact, cx-urd.9.1; release.yml and build-sign-upload.sh).
# The pin no longer picks what a release ships. It still names the daemon of
# the last hand-pinned release for the readers that need a fixed older build:
# cmux-tui.yml's upgrade-adoption test, ci-macos.yml's release-build check, the
# committed THIRD_PARTY_LICENSES.md (generate-third-party-notices.sh
# --tui-source pin) and the rust-daemon-client launcher's PIN.
#
# tree (default): the daemon built from this checkout's own cmux-tui source.
#   The key is a git tree hash of the binary's source inputs
#   (scripts/cmux-next/cmux-tui-tree-inputs.txt: the cmux-tui tree, the
#   ghostty-next gitlink, the reducer FFI build script, the macOS builder
#   switch and the Linux cross-build recipe), computed by
#   scripts/ci/cmux_tui_tree_key.py (`pin-cmux-tui.sh key`). That is key v2.
#   Key v1 also hashed the classic `ghostty` gitlink, which no cmux-tui binary
#   builds from since 0c9d74bc3ea (CMUX-TUI-TREE-KEY-V2). Until v1 goes away,
#   fetch and resolve-commit take the v2 publication, else the compatibility
#   publications of the same commit (v2-legacy, then v1).
#   The `cmux-tui artifacts` workflow runs on every trusted push to
#   feat-cmux-next and feat-cmux-next-acpmux that changes a runtime input.
#   GitHub filters pushes containing only cmux-tui/docs prose, so consumers
#   never wait for an unpublished docs-only key. Untrusted synthetic merge
#   refs are refused.
#   After the hosted build and the cmux_next_ daemon tests pass on that commit,
#   it publishes https://files.cmux.com/cmux-tui/tree/<key>/ with
#   cmux-tui-aarch64-apple-darwin, cmux-tui-aarch64-apple-darwin.sha256 and
#   source.json (the commit and run that built it). `fetch` downloads it to
#   cmux-tui/target/hosted/tree/<key>/cmux-tui and checks the published
#   sha256. When the key is not published yet it waits, printing progress, up
#   to CMUX_TUI_TREE_WAIT_SECONDS (default 2700), then fails. 0 looks once and
#   never waits, not even for an active artifacts run: the fleet suite lanes
#   (package-test-lane.sh, run-swift-testing-suites.sh) and the daemon tests
#   use it, so a miss skips their live-daemon suites at once instead of
#   holding a Mac. It never falls back to another binary. In CI the wait also
#   reads the cmux-tui artifacts runs of CMUX_TUI_TREE_PUBLISHER_SHA (the
#   pushed commit; needs GH_TOKEN with actions: read) every CMUX_TUI_TREE_RUN_CHECK_SECONDS (default 300) and fails
#   fast when two checks in a row find no active run: the runs were cancelled,
#   superseded (finished without publishing) or never started. An active run, or
#   an API it cannot read, keeps the bounded wait. A fleet build that already compiled this source
#   (the cmux recipe's cmux_tui_client phase sets CMUX_TUI_CLIENT_LOCAL)
#   is used instead when its build commit has the same key: `fetch` then
#   downloads nothing, and the bundle phase records source=tree-local-build.
#   An unmerged or synthetic merge tree is not published by an untrusted pin
#   branch. Re-run after a trusted feat-cmux-next publication, or bundle a
#   local build with CMUX_NEXT_TUI_BIN=<path>.
#   Uncommitted changes under cmux-tui/ (or a ghostty checkout that differs
#   from the gitlink) are not in the published binary, so `fetch` refuses
#   them unless CMUX_NEXT_TUI_ALLOW_DIRTY=1. CMUX_NEXT_TUI_BIN=<path> bundles a
#   local build instead.
#
# pin (`--pin` or CMUX_NEXT_TUI_MODE=pin; release builds no longer read it):
#   scripts/cmux-next/cmux-tui.pin names one commit, its public
#   commit-addressed binary, the publishing run (run=), the cmux-tui.yml run
#   that verified it (verified_run=) and the binary's sha256. No build needs
#   a pin bump; refresh it only to move the readers listed above:
#     1. ./scripts/verify-cmux-tui-hosted.sh --filter cmux_next_ on the commit.
#     2. Wait for a trusted feat-cmux-next publication of that commit's binaries.
#     3. ./scripts/cmux-next/pin-cmux-tui.sh pin --commit <sha> --verified-run <run-id>
#     4. Commit scripts/cmux-next/cmux-tui.pin; delete the helper branch.
#     5. GPLv3 source availability: tag the pinned commit (and every commit a
#        vendor pins) with an annotated tag and push it:
#          git tag -a cmux-tui-src-<first 11 of sha> <full sha> -m "source for vendored cmux-tui crates"
#          git push origin refs/tags/cmux-tui-src-<first 11 of sha>
#        Never move or delete these tags.
#     6. Third-party notices: when cmux-tui.pin moves, regenerate them with
#        ./scripts/cmux-next/generate-third-party-notices.sh and commit
#        THIRD_PARTY_LICENSES.md (and cmux-tui/build-support/notices/REVIEW.md
#        when it changes) with the pin. The cmux-tui-src-<first 11 of sha> tag
#        from step 5 must exist first; the generator refuses without it.
#
# App host (cmux-app-host, apps-v1): both modes also fetch the app host the
#   same build published, cmux-tui-app-host-<target> in the commit-addressed
#   manifest of the commit that built the binary (source.json's commit in tree
#   mode; app_host_url= and app_host_sha256= in the pin). It goes next to the
#   binary as cmux-app-host, sha256-checked. A build that published none bundles
#   none (tree mode records `none` in cmux-app-host.sha256; a pin without the
#   app_host fields stays valid), and the daemon then does not serve apps-v1.
#   The first-party Cloud app server rides the same way: cmux-tui-cloud-server-<target>
#   goes beside it as cmux-cloud-plugin (cmux-cloud-plugin.sha256; cloud_server_url= and
#   cloud_server_sha256= in the pin); without it the supervisor answers
#   apps.server_missing for cmux/cloud.
#   The browser host rides the same way too: cmux-tui-browser-host-<target> goes
#   beside it as cmux-browser-host (cmux-browser-host.sha256; browser_host_url=
#   and browser_host_sha256= in the pin), where the daemon looks for it (the
#   sibling of its own executable); without it the daemon has no browser host.
#   The agent screen-detection plugin rides the same way:
#   cmux-tui-agent-screen-detection-<target> goes beside it as
#   cmux-agent-screen-detection (cmux-agent-screen-detection.sha256;
#   agent_screen_detection_url= and agent_screen_detection_sha256= in the pin),
#   which the daemon runs by default (the sibling of its own executable); a pin
#   without those fields stays valid and bundles none. The slim terminal host rides
#   the same way, tree mode only: cmux-tui-host-<target> goes beside it as
#   cmux-tui-host (cmux-tui-host.sha256), which a macOS daemon runs every
#   terminal host from; without it hosts re-exec the daemon's own binary. The
#   terminal holder too: cmux-tui-holder-<target> goes beside it as cmux-holder
#   (cmux-holder.sha256), which the daemon starts every holder from; without it
#   the holder built into cmux-tui-host runs.
#   The optional login-time pre-read rides the same way: cmux-tui-launch-preread-<target>
#   goes beside it as cmux-launch-preread (cmux-launch-preread.sha256;
#   launch_preread_url= and launch_preread_sha256= in the pin). Older
#   publications without the reader bundle none.
#
# No mode needs GitHub credentials: downloads are public and sha256-checked.
#
# Usage: pin-cmux-tui.sh fetch [--tree|--pin] | fetch-acpmux | path [--tree|--pin] | key [--version v1|v2|v2-legacy] [--rev <rev>]
#        | app-host-path [--tree|--pin] (where fetch puts the app host)
#        | cloud-server-path [--tree|--pin] (where fetch puts cmux-cloud-plugin)
#        | browser-host-path [--tree|--pin] (where fetch puts cmux-browser-host)
#        | agent-screen-detection-path [--tree|--pin] (where fetch puts cmux-agent-screen-detection)
#        | launch-preread-path [--tree|--pin] (where fetch puts cmux-launch-preread)
#        | acpmux-path (where fetch-acpmux puts the selected target companion, acpmux.exe on Windows;
#          defaults to host target, CMUX_TUI_TREE_TARGET overrides it. On macOS arm64,
#          fetch-acpmux also brings the x86_64 slice when CMUX_NEXT_ACPMUX_ARCHS asks for it.)
#        | resolve-commit (the commit that published this tree; waits for it)
#        | resolve-exact (release and RC builds: resolve-commit for HEAD itself, printed
#          as commit=, key=, source_commit= (HEAD), tip_key=, behind=0 and behind_hours=0
#          lines like resolve-newest-published, so app and daemon come from this commit)
#        | resolve-newest-published (nightly: newest verified published tree in the last
#          CMUX_TUI_TREE_SEARCH_COMMITS commits, default 50, and CMUX_TUI_TREE_MAX_AGE_HOURS,
#          default 24; a hit never waits, and in nightly.yml a miss waits once, up to
#          CMUX_TUI_TREE_TIP_WAIT_SECONDS (3000), for the tip's active publisher; CMUX_TUI_TREE_SAME_PATHS, space-separated
#          paths, skips a commit whose copy of any of them differs from the tip's;
#          no Mac Release compile is required: the nightly compiles the app itself)
#        | runs-state <commit> (its cmux-tui artifacts runs: active, none, unknown, or "ended <conclusions>")
#        | active-publisher <key> (the head commit of an active cmux-tui artifacts run whose
#          commit has tree <key>; nothing when none; "unknown" when the runs cannot all be read;
#          CMUX_TUI_TREE_SKIP_PUBLISHERS, space-separated commits, are passed over)
#        | run-progress <commit> (its active cmux-tui artifacts runs, from their jobs:
#          building, rebuilding, "failed <job>: <url>", "stalled <what>", none or unknown)
#        | tree-publisher <key> <candidate>... (who will publish tree <key>, the nightly's one
#          reading for resolve-tree-pending.sh and await-tree-client.sh: "building <commit>",
#          "rebuilding <commit>", "stuck <why>", ended, none or unknown; see tree_publisher)
#        | verify-key <key> (commit=<publishing commit> when tree <key> is published and its
#          manifest sha256 verifies; exit 1 not published (a 404), 3 a read failure or unverifiable)
#        | wait (wait for the tree; superseded=true output for a superseded commit)
#        | fallback-key (fleet suites: when HEAD has the tree of its base,
#          CMUX_TUI_TREE_FALLBACK_BASE (default origin/feat-cmux-next), print the newest
#          published tree's key, as CI's CMUX_TUI_TREE_BASE_FALLBACK; else exit 1)
#        | same-daemon-key (warm-slot DEV builds, loop.py: HEAD's own tree is not
#          published, so print the key of the newest published tree whose commit has
#          HEAD's copy of every tree input but the test-time ones (TEST_ONLY_TREE_INPUTS):
#          its cmux-tui, acpmux and hosts are the binaries HEAD's tree would build.
#          Exit 0 printed; 3 HEAD's own tree is published (use it); 1 none, so build
#          the daemons locally; 4 could not tell (a read failure))
#        With CMUX_TUI_TREE_DISPATCH=1, a missing tree is reported for trusted
#        publication or a local build; no helper ref is created.
#        | probe (the cmux-next same-tree check: look once, never wait; writes tree_state=
#          ready|deferred|superseded|failed|skipped, tree_key=, tree_fetch_key= and
#          tree_reason= to GITHUB_OUTPUT)
#        | local-build <binary> (exit 0 when that build has this checkout's key)
#        | show | pin --commit <sha> [--verified-run <id>]
set -euo pipefail
# A stalled git transfer (under 1 KB/s for 120 s) ends instead of holding the nightly (run 44232805509).
export GIT_HTTP_LOW_SPEED_LIMIT="${GIT_HTTP_LOW_SPEED_LIMIT:-1}" GIT_HTTP_LOW_SPEED_TIME="${GIT_HTTP_LOW_SPEED_TIME:-120}"

# The binary the cmux-next app bundles and the gate commands (probe, wait,
# resolve-commit, resolve-newest-published, pin) read on any host.
GATE_TARGET="aarch64-apple-darwin"
TARGET="$GATE_TARGET"
BASE="${CMUX_TUI_PIN_BASE:-https://files.cmux.com/cmux-tui}"

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd "$script_dir/../.." && pwd)"
pin_file="$script_dir/cmux-tui.pin"

usage() { awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"; }

# Git Bash on Windows has sha256sum; macOS has shasum.
sha256_of() { if command -v shasum >/dev/null 2>&1; then shasum -a 256 "$1"; else sha256sum "$1"; fi | awk '{print $1}'; }
pin_field() { awk -F= -v k="$1" '$1==k{sub(/^[^=]*=/, ""); print; exit}' "$pin_file"; }

read_pin() {
  [[ -f "$pin_file" ]] || { echo "error: no pin at $pin_file" >&2; exit 1; }
  pin_commit="$(pin_field commit)"
  pin_run="$(pin_field run)"
  pin_url="$(pin_field url)"
  pin_sha256="$(pin_field sha256)"
  [[ "$pin_commit" =~ ^[0-9a-f]{40}$ && "$pin_sha256" =~ ^[0-9a-f]{64}$ && "$pin_url" == https://* ]] || {
    echo "error: malformed pin $pin_file (needs commit=, url=https://..., sha256=)" >&2; exit 1; }
  pin_app_host_url="$(pin_field app_host_url)"
  pin_app_host_sha256="$(pin_field app_host_sha256)"
  if [[ -n "$pin_app_host_url$pin_app_host_sha256" ]]; then
    [[ "$pin_app_host_url" == https://* && "$pin_app_host_sha256" =~ ^[0-9a-f]{64}$ ]] || {
      echo "error: malformed pin $pin_file (app_host_url= and app_host_sha256= go together)" >&2; exit 1; }
  fi
  pin_cloud_server_url="$(pin_field cloud_server_url)"
  pin_cloud_server_sha256="$(pin_field cloud_server_sha256)"
  if [[ -n "$pin_cloud_server_url$pin_cloud_server_sha256" ]]; then
    [[ "$pin_cloud_server_url" == https://* && "$pin_cloud_server_sha256" =~ ^[0-9a-f]{64}$ ]] || {
      echo "error: malformed pin $pin_file (cloud_server_url= and cloud_server_sha256= go together)" >&2; exit 1; }
  fi
  pin_browser_host_url="$(pin_field browser_host_url)"
  pin_browser_host_sha256="$(pin_field browser_host_sha256)"
  if [[ -n "$pin_browser_host_url$pin_browser_host_sha256" ]]; then
    [[ "$pin_browser_host_url" == https://* && "$pin_browser_host_sha256" =~ ^[0-9a-f]{64}$ ]] || {
      echo "error: malformed pin $pin_file (browser_host_url= and browser_host_sha256= go together)" >&2; exit 1; }
  fi
  pin_agent_screen_detection_url="$(pin_field agent_screen_detection_url)"
  pin_agent_screen_detection_sha256="$(pin_field agent_screen_detection_sha256)"
  if [[ -n "$pin_agent_screen_detection_url$pin_agent_screen_detection_sha256" ]]; then
    [[ "$pin_agent_screen_detection_url" == https://* && "$pin_agent_screen_detection_sha256" =~ ^[0-9a-f]{64}$ ]] || {
      echo "error: malformed pin $pin_file (agent_screen_detection_url= and agent_screen_detection_sha256= go together)" >&2; exit 1; }
  fi
  pin_launch_preread_url="$(pin_field launch_preread_url)"
  pin_launch_preread_sha256="$(pin_field launch_preread_sha256)"
  if [[ -n "$pin_launch_preread_url$pin_launch_preread_sha256" ]]; then
    [[ "$pin_launch_preread_url" == https://* && "$pin_launch_preread_sha256" =~ ^[0-9a-f]{64}$ ]] || {
      echo "error: malformed pin $pin_file (launch_preread_url= and launch_preread_sha256= go together)" >&2; exit 1; }
  fi
}

# Downloads $1 to $2 with retries; never follows to a non-HTTPS URL.
# curl's own --retry skips many transient network failures (exit 35 "Recv
# failure", 56 "connection reset"): a fleet build fetched three companions from
# a published manifest, then lost the fourth download to one timed-out TLS read
# and failed the job (cx-4pdg, 2026-10-11). So every failure except an HTTP
# error (exit 22: the object is not there, which callers poll for) is retried
# here, with a short backoff. The HTTP status decides what is an HTTP error, not
# the exit code: macOS curl 8.7.1 over HTTP/2 exits 56, not 22, on a --fail 404,
# so every unpublished key cost 4 attempts and 12 s of backoff, and the nightly's
# fallback search (resolve-tree-pending.sh) spent 6 to 12 min of each build
# walking 24 to 48 of them (nightly-next runs 44990363506, 44992267457,
# 44993740115). A 4xx returns 22 at once (curl's --retry already retried 408
# and 429); a transfer that failed with no status (000) or a 2xx is retried.
# A slow link moves the 280 MB binary at about 0.2 MB/s, so one 600 s attempt never finishes it
# and four restarts from zero (run 49869922728, scheme compile) failed the job after 40 min. A
# retry inside one call resumes the partial file (curl -C -); the file is removed first, so a
# stale one from an earlier call is never continued, and removed again when the server rejects
# the range (curl 33 or HTTP 416). Published objects are immutable and every caller verifies a
# checksum or parses the file, so a resumed download is checked as before.
download() {
  local attempt=1 rc=0 code=""
  rm -f "$2"
  while :; do
    rc=0
    # --retry-max-time with --max-time bounds each call (Retry-After overrides --retry-delay).
    code="$(curl -fsSL --proto '=https' --retry 4 --retry-delay 2 --connect-timeout 20 --max-time 600 --retry-max-time 300 \
      -C - -w '%{http_code}' -o "$2" "$1")" || rc=$?
    if (( rc == 33 )) || [[ "$code" == 416 ]]; then rm -f "$2"; rc=33; code=""; fi
    if (( rc != 0 )) && [[ "$code" =~ ^4[0-9][0-9]$ ]]; then rm -f "$2"; return 22; fi
    (( rc == 0 || rc == 22 || attempt >= ${CMUX_TUI_DOWNLOAD_ATTEMPTS:-4} )) && return "$rc"
    echo "warning: download of $1 failed (curl exit $rc, attempt $attempt); retrying" >&2
    sleep "$(( attempt * ${CMUX_TUI_DOWNLOAD_BACKOFF_SECONDS:-2} ))"
    attempt=$((attempt + 1))
  done
}

# The tree key of <rev> (default HEAD) is derived from
# cmux-tui-tree-inputs.txt, so changes such as the layout-reducer FFI build
# script cannot silently reuse a stale publication.
tree_key() {
  tree_key_of v2 "${1:-HEAD}"
}
# The compatibility key of <rev> using the pre-docs v2 algorithm. Trees
# published before docs-only filtering may exist only under this key.
legacy_tree_key() {
  tree_key_of v2-legacy "${1:-HEAD}" 2>/dev/null || true
  tree_key_of v1 "${1:-HEAD}" 2>/dev/null || true
}
# tree_key_of <version> <rev>: cmux_tui_tree_key.py's key, memoized in CMUX_TUI_TREE_KEY_CACHE (a
# directory; scripts/reload.sh sets it) when that is set. A key is a function of the commit, the
# key script and the checkout's inputs list (read for a revision without its own), so the cache is
# addressed by all three and a change to any of them computes afresh. One reload computed the same
# keys about ten times (fetch, fetch-acpmux, the bundle phase's key and path), each a Python and git
# pass of most of a second (dev-loop-ceiling startup_loop: "Python 12.6 s" unattributed per round).
# Unset (tests, CI, a hand run), every call runs the script as before.
tree_key_cache_tag=""
tree_key_of() {
  local version="$1" rev="$2" dir="${CMUX_TUI_TREE_KEY_CACHE:-}" commit file key tmp
  local script="$repo_root/scripts/ci/cmux_tui_tree_key.py"
  if [[ -n "$dir" ]] && commit="$(GIT_NO_LAZY_FETCH=1 git -C "$repo_root" rev-parse -q --verify "$rev^{commit}" 2>/dev/null)" &&
    [[ "$commit" =~ ^[0-9a-f]{40}$ ]]; then
    if [[ -z "$tree_key_cache_tag" ]]; then
      tree_key_cache_tag="$(git -C "$repo_root" hash-object "$script" "$repo_root/scripts/cmux-next/cmux-tui-tree-inputs.txt" 2>/dev/null |
        tr '\n' '-')" || tree_key_cache_tag=""
      [[ "$tree_key_cache_tag" =~ ^[0-9a-f]{40}-[0-9a-f]{40}-$ ]] || tree_key_cache_tag=none
    fi
    if [[ "$tree_key_cache_tag" != none ]]; then
      file="$dir/$tree_key_cache_tag$version-$commit"
      if [[ -f "$file" ]] && key="$(cat "$file" 2>/dev/null)" && [[ "$key" =~ ^[0-9a-f]{40}$ ]]; then
        echo "$key"
        return 0
      fi
      local rc=0
      key="$(python3 "$script" --version "$version" "$commit")" || rc=$?
      [[ -z "$key" ]] || echo "$key"
      (( rc == 0 )) || return "$rc"
      if [[ "$key" =~ ^[0-9a-f]{40}$ ]] && mkdir -p "$dir" 2>/dev/null && tmp="$(mktemp "$dir/.key.XXXXXX" 2>/dev/null)"; then
        printf '%s\n' "$key" > "$tmp" && mv -f "$tmp" "$file" 2>/dev/null || rm -f "$tmp"
      fi
      return 0
    fi
  fi
  python3 "$script" --version "$version" "$rev"
}
# The tree this checkout fetches and bundles: its own, or CMUX_TUI_TREE_KEY.
# cmux-next path routing sets that for a pull request that changes no
# cmux-tui path and whose own tree is not published (probe's tree_fetch_key):
# the tree jobs then run against the newest published tree in its history.
checkout_tree_key() {
  if [[ -n "${CMUX_TUI_TREE_KEY:-}" ]]; then
    [[ "$CMUX_TUI_TREE_KEY" =~ ^[0-9a-f]{40}$ ]] || { echo "error: CMUX_TUI_TREE_KEY must be a 40-hex tree key" >&2; exit 2; }
    echo "$CMUX_TUI_TREE_KEY"
  else
    tree_key HEAD
  fi
}
# The checkout's compatibility keys; none for an explicit CMUX_TUI_TREE_KEY.
checkout_legacy_tree_key() {
  [[ -n "${CMUX_TUI_TREE_KEY:-}" ]] || legacy_tree_key HEAD
}

mode_from_args() {
  mode="${CMUX_NEXT_TUI_MODE:-tree}"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --tree) mode=tree ;;
      --pin) mode=pin ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  [[ "$mode" == tree || "$mode" == pin ]] || { echo "error: CMUX_NEXT_TUI_MODE must be tree or pin, not '$mode'" >&2; exit 2; }
}

# Tree mode fetch and the *-path commands use the host's target: macOS gets the
# arm64 app daemon (its path is unchanged), Linux the static musl daemon of its
# architecture (Linux daemon mode), Windows x86_64 (Git Bash, MSYS2, Cygwin) the
# x86_64-pc-windows-gnu daemon (cmux-tui-x86_64-pc-windows-gnu.exe in the tree,
# fetched as cmux-tui.exe; published unsigned, sha256-checked like the others).
# CMUX_TUI_TREE_TARGET overrides the host.
host_tree_target() {
  if [[ -n "${CMUX_TUI_TREE_TARGET:-}" ]]; then echo "$CMUX_TUI_TREE_TARGET"; return 0; fi
  case "$(uname -s)/$(uname -m)" in
    Darwin/*) echo "$GATE_TARGET" ;;
    Linux/x86_64|Linux/amd64) echo x86_64-unknown-linux-musl ;;
    Linux/aarch64|Linux/arm64) echo aarch64-unknown-linux-musl ;;
    MINGW*/x86_64|MSYS*/x86_64|CYGWIN*/x86_64|Windows_NT/x86_64|MINGW*/amd64|MSYS*/amd64|CYGWIN*/amd64|Windows_NT/amd64)
      echo x86_64-pc-windows-gnu ;;
    *) echo "error: no cmux-tui tree target for $(uname -s) $(uname -m); set CMUX_TUI_TREE_TARGET" >&2; exit 2 ;;
  esac
}

# Windows targets publish and fetch with an .exe suffix.
exe_suffix() { [[ "$TARGET" == *-windows-* ]] && echo .exe || true; }
# The tree object of TARGET's daemon, and the file fetch writes it to.
tree_asset() { echo "cmux-tui-$TARGET$(exe_suffix)"; }
tree_binary_file() { echo "cmux-tui$(exe_suffix)"; }

# CMUX_TUI_TREE_STORE=DIR keeps the fetched trees in DIR/<key> instead of this checkout's target dir: one copy per
# Mac, shared by every checkout on it (the warm slots set it, scripts/cmux-next/loop.py TREE_STORE). A tree key is
# the hash of the cmux-tui source, so a key fetched once is never fetched again on that Mac.
tree_dir() {
  local root="${CMUX_TUI_TREE_STORE:-$repo_root/cmux-tui/target/hosted/tree}"
  if [[ "$TARGET" == "$GATE_TARGET" ]]; then
    echo "$root/$1"
  else
    echo "$root/$1/$TARGET"
  fi
}

# Trees published before the Linux targets carry only the macOS binaries. On
# such a tree, fail now instead of waiting for a target that will never appear.
require_target_in_tree() {
  local key="$1" legacy="$2" target="$TARGET" gate_published=false
  [[ "$target" == "$GATE_TARGET" ]] && return 0
  TARGET="$GATE_TARGET"
  tree_published "$key" "$legacy" && gate_published=true
  TARGET="$target"
  if [[ "$gate_published" == true ]] && ! tree_published "$key" "$legacy"; then
    if [[ -n "$(exe_suffix)" ]]; then
      # Pushes never build Windows (cmux-tui-artifacts.yml build-windows): only
      # a dispatch with include_windows publishes it: say so.
      {
        echo "error: no Windows daemon published for tree $key ($(tree_asset)). Pushes publish no Windows"
        echo "  daemon; publish it with: gh workflow run cmux-tui-artifacts.yml --ref <branch> -f include_windows=true"
        echo "  (its publish-tree-windows adds it to the tree), or use a local build (CMUX2_TUI_BIN / CMUX_NEXT_TUI_BIN)."
      } >&2
      exit 1
    fi
    {
      echo "error: cmux-tui tree $key was published without $target (it predates the $target tree target)."
      echo "  Trees carry Linux binaries from the first cmux-tui change after they were added;"
      echo "  until then use a local build (CMUX2_TUI_BIN / CMUX_NEXT_TUI_BIN) or a newer tree."
    } >&2
    exit 1
  fi
}

# B2 evidence (CMUX-TUI-TREE-KEY-V2): "<key> (v2)" or
# "<key> (compatibility fallback)" for the compatibility publication actually read.
# for the publication actually read. <key> is published_key, <v2 key> the
# checkout's key.
tree_source_label() { [[ "$1" == "$2" ]] && echo "$1 (v2)" || echo "$1 (compatibility fallback)"; }

# Refuses a checkout whose cmux-tui source differs from the committed tree:
# the published binary would not contain those edits.
refuse_dirty_source() {
  [[ "${CMUX_NEXT_TUI_ALLOW_DIRTY:-}" == 1 ]] && return 0
  local dirty
  dirty="$(git -C "$repo_root" status --porcelain --ignore-submodules=dirty -- cmux-tui ghostty-next 2>/dev/null || true)"
  [[ -z "$dirty" ]] && return 0
  {
    echo "error: uncommitted cmux-tui source changes are not in any published cmux-tui binary:"
    printf '%s\n' "$dirty" | head -n 20 | sed 's/^/  /'
    echo "  Commit and push them (see --help to publish the tree), bundle a local build with"
    echo "  CMUX_NEXT_TUI_BIN=<path>, or set CMUX_NEXT_TUI_ALLOW_DIRTY=1 to bundle the committed tree."
    echo "  On an nx-remote host: warm trees are dirty by design (nx-remote copies your local"
    echo "  worktree files over a warm tree whose git HEAD is older); for a tagged build that"
    echo "  bundles cmux-tui, use \`nx-remote --ref <pushed sha>\` (a fresh tree)."
  } >&2
  exit 1
}

# The job's deadline (JOB_END_EPOCH): no rate-limit wait sleeps into the runner's kill.
[ -f "$(dirname "${BASH_SOURCE[0]}")/../ci/job_deadline.sh" ] && . "$(dirname "${BASH_SOURCE[0]}")/../ci/job_deadline.sh"
type job_deadline_fits >/dev/null 2>&1 || job_deadline_fits() { return 0; }

# GitHub API rate limits wait instead of failing. The installation's REST
# budget is shared by every workflow; when it hit 0 (2026-10-30, 06:48Z to
# 07:25Z), every feat-cmux-next push's path routing read the artifacts runs as
# unreadable and failed its same-tree cmux-tui job, run 41018375309. A refused
# read now waits for the reset GitHub names (Retry-After, else
# x-ratelimit-reset) and reads again, within CMUX_TUI_TREE_RATE_LIMIT_WAIT_SECONDS
# (default 60) for this whole invocation. A reset further off than that is
# reported as rate-limited, never as "no run" (the probe defers on it).
rate_limit_budget="${CMUX_TUI_TREE_RATE_LIMIT_WAIT_SECONDS:-60}"
[[ "$rate_limit_budget" =~ ^(0|[1-9][0-9]*)$ ]] || rate_limit_budget=60
rate_limit_deadline=$(( $(date +%s) + rate_limit_budget ))

# rate_limit_wait <status> <headers file>: with the response body on stdin,
# prints the seconds until GitHub accepts the call again when the response is a
# rate-limit refusal: HTTP 429, or 403 with x-ratelimit-remaining: 0, a
# Retry-After, or a body naming a rate limit (the secondary limit sends no
# reset; 60 s then). Exit 1 for any other response (a permission 403 included).
rate_limit_wait() {
  python3 -c '
import re, sys
status, path, now = sys.argv[1], sys.argv[2], int(sys.argv[3])
body = sys.stdin.read()
headers = {}
for line in open(path, encoding="latin-1"):
    if line.upper().startswith("HTTP/"):
        headers = {}  # a redirect: only the last response counts
        continue
    name, sep, value = line.partition(":")
    if sep:
        headers[name.strip().lower()] = value.strip()
retry = headers.get("retry-after", "")
remaining = headers.get("x-ratelimit-remaining", "")
reset = headers.get("x-ratelimit-reset", "")
named = re.search(r"rate limit|abuse detection|too many requests", body, re.IGNORECASE)
if status != "429" and not (status == "403" and (remaining == "0" or retry.isdigit() or named)):
    sys.exit(1)
if retry.isdigit():
    wait = int(retry)
elif remaining == "0" and reset.isdigit():
    wait = int(reset) - now + 1
else:
    wait = 60
print(max(1, wait))
' "$1" "$2" "$(date +%s)"
}

# github_get <url>: one GitHub REST GET, the body on
# stdout. Exit 0 read; 1 any other failure, as a plain `curl -f` read; 4 still
# refused for the rate limit because its reset is past rate_limit_deadline.
# RATE_LIMIT_MOVES_TO_A_SPARE: a rate-limited read goes out again at once on the
# next token of GH_TOKEN_SPARES (space-separated; the CI pool's tokens) before it
# waits. Nightly 46095639816 read the runs on github.token alone; the installation's
# hour was spent ("API rate limit exceeded for installation", 02:35Z), so every
# check for 25 min answered unknown while the tree's run was building.
# The Nightly read pool takes precedence for these GETs. The workflow token is
# tried last, including when an App token expires during the job.
github_get() {
  local url="$1" headers body rc status wait refusal auth=() spares=() spare_at=0
  local primary="${GH_TOKEN:-}" spare_tokens="${GH_TOKEN_SPARES:-}"
  if [[ -n "${CMUX_TUI_TREE_READ_TOKEN:-}" ]]; then
    primary="$CMUX_TUI_TREE_READ_TOKEN"
    spare_tokens="${CMUX_TUI_TREE_READ_SPARES:-} ${GH_TOKEN:-}"
  fi
  [[ -n "$primary" ]] && auth=(-H "Authorization: Bearer $primary")
  read -r -a spares < <(printf '%s\n' "$spare_tokens") || true
  headers="$(mktemp "${TMPDIR:-/tmp}/cmux-tui-api.XXXXXX")" || return 1
  while :; do
    : > "$headers"
    rc=0
    body="$(curl -sSL --connect-timeout 10 --max-time 30 -D "$headers" ${auth[@]+"${auth[@]}"} \
      -H "Accept: application/vnd.github+json" \
      -H "X-GitHub-Api-Version: 2022-11-28" "$url" 2>/dev/null)" || rc=$?
    status="$(awk '{ sub(/\r$/, "") } toupper($1) ~ /^HTTP\// { code = $2 } END { print code }' "$headers" 2>/dev/null)"
    # No status line: a non-HTTP URL (the tests' file://) read by curl itself.
    if (( rc == 0 )) && [[ -z "$status" || "$status" == 2?? ]]; then
      rm -f "$headers"; printf '%s\n' "$body"; return 0
    fi
    if (( rc != 0 )); then
      rm -f "$headers"; return 1
    fi
    refusal="rate limit"
    if ! wait="$(rate_limit_wait "$status" "$headers" < <(printf '%s\n' "$body"))"; then
      if [[ -z "${CMUX_TUI_TREE_READ_TOKEN:-}" || ( "$status" != 401 && "$status" != 403 ) ]]; then
        rm -f "$headers"; return 1
      fi
      refusal="read credential refused"
    fi
    while (( spare_at < ${#spares[@]} )) && [[ -z "${spares[$spare_at]}" || "${spares[$spare_at]}" == "$primary" ]]; do
      spare_at=$(( spare_at + 1 ))
    done
    if (( spare_at < ${#spares[@]} )); then
      echo "note: GitHub API $refusal (HTTP $status) on ${url%%\?*}; reading again on spare token $(( spare_at + 1 )) of ${#spares[@]}" >&2
      auth=(-H "Authorization: Bearer ${spares[$spare_at]}")
      spare_at=$(( spare_at + 1 ))
      continue
    fi
    if [[ -z "$wait" ]]; then
      rm -f "$headers"; return 1
    fi
    if (( $(date +%s) + wait > rate_limit_deadline )) || ! job_deadline_fits "$wait" "GitHub read ${url%%\?*}"; then
      echo "note: GitHub API rate limit (HTTP $status) on ${url%%\?*}: it resets in ${wait}s, past this check's rate-limit wait (CMUX_TUI_TREE_RATE_LIMIT_WAIT_SECONDS=$rate_limit_budget)" >&2
      rm -f "$headers"; return 4
    fi
    echo "note: GitHub API rate limit (HTTP $status) on ${url%%\?*}; waiting ${wait}s for the reset, then reading again" >&2
    sleep "$wait"
  done
}

# Prints the state of the cmux-tui artifacts runs for commit <sha>, one line:
#   active               a run is queued, waiting or in progress
#   ended <runs>         every run completed; <runs> lists conclusion: url
#   none                 no run exists for the commit
#   unknown              the API could not be read (the caller keeps waiting),
#                        a rate limit past this invocation's wait included
artifacts_runs_state() {
  local state
  state="$(artifacts_runs_state_or_limited "$1")"
  [[ "$state" != rate-limited ]] || state=unknown
  echo "$state"
}

# artifacts_runs_state, except that a rate limit whose reset is past this
# invocation's wait prints rate-limited instead of unknown (the probe defers on it).
artifacts_runs_state_or_limited() {
  local sha="$1" url body rc=0
  url="${GITHUB_API_URL:-https://api.github.com}/repos/${GITHUB_REPOSITORY:-manaflow-ai/cmux}/actions/workflows/cmux-tui-artifacts.yml/runs?head_sha=$sha&per_page=20"
  # manaflow-ai/cmux is public: without GH_TOKEN (a fleet host) the read is unauthenticated,
  # 60 an hour per address, and the wait checks at most every CMUX_TUI_TREE_RUN_CHECK_SECONDS.
  body="$(github_get "$url")" || rc=$?
  if (( rc == 4 )); then echo rate-limited; return 0; fi
  (( rc == 0 )) || { echo unknown; return 0; }
  python3 -c '
import json, sys
try:
    runs = json.loads(sys.stdin.read())["workflow_runs"]
    assert isinstance(runs, list) and all(isinstance(r, dict) for r in runs)
except Exception:
    print("unknown"); sys.exit(0)
if not runs:
    print("none")
elif any(r.get("status") != "completed" for r in runs):
    print("active")
else:
    print("ended " + ", ".join("%s: %s" % (r.get("conclusion") or "unknown", r.get("html_url") or r.get("id")) for r in runs))
' < <(printf '%s\n' "$body") 2>/dev/null || echo unknown
}

# Prints how cmux-tui artifacts runs of commit <sha> are doing, one line,
# from their jobs, so a waiter follows the run's live state instead of only "active":
#   building             a run is making progress: nothing below holds for it
#   compiling            as building, while a preflight or build job is unfinished; only with
#                        CMUX_TUI_TREE_REPORT_COMPILING=1 (else such a run reads "building")
#   rebuilding           as building, but its primary macOS leg failed (a runner shutdown, mostly)
#                        and build-darwin-fallback is rebuilding it, so the tree lands about
#                        30 min later than a clean run's; await-tree-client.sh waits for it
#   failed <job> (<rustc error>; ...) (the last attempt): <url>
#                        an active run's build leg failed on a compile error of the source's, on any
#                        attempt: no re-run changes it, so the waiter stops at once and names it
#   failed <job>: <url>  every active run has a failed preflight, build or publish job on its last
#                        retry attempt, so none publishes the tree; "<job> (the last attempt): <url>"
#                        when that run is on attempt MAX_ATTEMPTS, so no retry follows either
#   stalled <what>       every active run is stuck: a job (or the run itself, with no
#                        jobs yet) has waited for a runner longer than
#                        CMUX_TUI_TREE_RUNNER_STALL_SECONDS (default 900)
#   none                 no run, or the newest completed run has no required-job failure
#   unknown              the runs or a run's jobs could not be read (keep waiting)
# A queued job is one with no runner: GitHub lists it before any runner takes it.
artifacts_run_progress() {
  local sha="$1" api runs body ids id jobs_dir verdicts=() stall now
  stall="${CMUX_TUI_TREE_RUNNER_STALL_SECONDS:-900}"
  [[ "$stall" =~ ^[1-9][0-9]*$ ]] || stall=900
  now="$(date +%s)"; now="${now%%.*}"
  api="${GITHUB_API_URL:-https://api.github.com}/repos/${GITHUB_REPOSITORY:-manaflow-ai/cmux}"
  runs="$(github_get "$api/actions/workflows/cmux-tui-artifacts.yml/runs?head_sha=$sha&per_page=20")" || { echo unknown; return 0; }
  ids="$(python3 -c '
import json, sys
try:
    runs = json.loads(sys.stdin.read())["workflow_runs"]
except Exception:
    print("unknown"); sys.exit(0)
assert isinstance(runs, list) and all(isinstance(r, dict) for r in runs)
active = [r for r in runs if r.get("status") != "completed"]
# Active retries take precedence over older terminal attempts. With none active,
# inspect the newest run so a completed preflight failure keeps its job and URL.
for r in active or runs[:1]:
    print(r.get("id"))
' < <(printf '%s\n' "$runs") 2>/dev/null || echo unknown)"
  [[ "$ids" != unknown ]] || { echo unknown; return 0; }
  [[ -n "$ids" ]] || { echo none; return 0; }
  jobs_dir="$(mktemp -d "${TMPDIR:-/tmp}/cmux-tui-jobs.XXXXXX")" || { echo unknown; return 0; }
  mkdir -p "$jobs_dir/jobs"
  printf '%s\n' "$runs" > "$jobs_dir/runs.json"
  while read -r id; do
    [[ "$id" =~ ^[0-9]+$ ]] || { rm -rf "$jobs_dir"; echo unknown; return 0; }
    body="$(github_get "$api/actions/runs/$id/jobs?filter=latest&per_page=100")" || { rm -rf "$jobs_dir"; echo unknown; return 0; }
    printf '%s\n' "$body" > "$jobs_dir/jobs/$id"
  done < <(printf '%s\n' "$ids")
  CMUX_TUI_CI_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../ci" 2>/dev/null && pwd)" python3 - "$jobs_dir" "$now" "$stall" "${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY:-manaflow-ai/cmux}" <<'PY' 2>/dev/null || echo unknown
import datetime, json, os, re, sys
jobs_dir, now, stall, web = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), sys.argv[4]
runs = {str(r.get("id")): r for r in json.load(open(os.path.join(jobs_dir, "runs.json")))["workflow_runs"] if isinstance(r, dict)}
# Jobs whose failure means the run publishes no tree: preflight, builds and publish. The
# primary macOS leg is left out: build-darwin-fallback rebuilds it when it fails.
REQUIRED = re.compile(r"^(cmux-tui tree preflight$|build(-linux|-linux-retry|-darwin-fallback)?( / |$)|plan the (Intel )?macOS fallback build$|publish (to R2|tree-addressed))")
DARWIN_PRIMARY = re.compile(r"^build / .*-apple-darwin")
PREBUILD = re.compile(r"^(cmux-tui tree preflight$|build(-linux|-linux-retry|-darwin-fallback)?( / |$))")
# cmux-tui-artifacts-retry re-runs a failed run's failed jobs until attempt MAX_ATTEMPTS
# (scripts/ci/cmux_tui_artifacts_retry.py): an active attempt before the last is not final.
# A completed failure retains its error; callers give retries two observations to start.
# (tree 453a2f94 published on such a retry, 2026-11-18).
MAX_ATTEMPTS = 3
def age(stamp):
    if not stamp:
        return 0
    t = datetime.datetime.strptime(stamp, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=datetime.timezone.utc)
    return now - int(t.timestamp())
STOPPED = "stop the Linux legs: the commit does not compile"
leg_class = None
try:
    import importlib.util
    _spec = importlib.util.spec_from_file_location("cmux_tui_linux_retry_plan", os.path.join(os.environ.get("CMUX_TUI_CI_DIR", ""), "cmux_tui_linux_retry_plan.py"))
    leg_class = importlib.util.module_from_spec(_spec)
    _spec.loader.exec_module(leg_class)
except Exception:
    leg_class = None
def job_log(job):
    """The job's log through gh, or None (no gh, no token, a log GitHub does not serve)."""
    import subprocess
    repo = os.environ.get("GITHUB_REPOSITORY") or "manaflow-ai/cmux"
    env = os.environ.copy()
    if env.get("CMUX_TUI_TREE_READ_TOKEN"):
        env["GH_TOKEN_SPARES"] = " ".join((env.get("CMUX_TUI_TREE_READ_SPARES", ""), env.get("GH_TOKEN", "")))
        env["GH_TOKEN"] = env["CMUX_TUI_TREE_READ_TOKEN"]
    try:
        done = subprocess.run(["gh", "api", f"repos/{repo}/actions/jobs/{job.get('id')}/logs"],
                              capture_output=True, text=True, timeout=60, stdin=subprocess.DEVNULL, env=env)
    except Exception:
        return None
    return done.stdout if done.returncode == 0 else None
failed, stalled = [], []
for run_id in sorted(os.listdir(os.path.join(jobs_dir, "jobs"))):
    run = runs.get(run_id, {})
    jobs = json.load(open(os.path.join(jobs_dir, "jobs", run_id)))["jobs"]
    url = run.get("html_url") or f"{web}/actions/runs/{run_id}"
    bad = [j for j in jobs if j.get("conclusion") in ("failure", "timed_out", "cancelled")
           and REQUIRED.match(j.get("name", "")) and not DARWIN_PRIMARY.match(j.get("name", ""))]
    # COMPILE_ERROR_ENDS_THE_WAIT: a leg of an active run that failed in its compile step on a rustc
    # error of the source's fails again on every re-run (cmux_tui_artifacts_retry.py never re-runs it),
    # so it is final now, on any attempt, and the waiter stops at this check with the error named
    # instead of counting the run's other legs as progress. One log read per such leg; a log that
    # cannot be read is no evidence and the run reads as before. A leg that lost its runner or failed
    # in setup is built again in the same run (build-linux-retry), so it stays "building".
    compile_red = ""
    if bad and run.get("status") != "completed" and leg_class is not None:
        for j in bad:
            if " / build " not in j.get("name", "") or not any(
                    (s.get("name") or "").startswith(leg_class.VERDICT_STEPS) and s.get("conclusion") == "failure"
                    for s in j.get("steps") or []):
                continue
            kind, why = leg_class.classify(j, job_log(j))
            if kind == "compile-error":
                compile_red = f"{j['name']} ({why}; no re-run changes a compile error) (the last attempt): {url}"
                break
    # The warm compile check beside the legs (cmux-tui-artifacts.yml compile-check-fleet) found a compile error and
    # cancelled the Linux legs: final on any attempt, as above.
    if not compile_red and any(j.get("name") == STOPPED and j.get("conclusion") == "failure" for j in jobs):
        compile_red = f"{STOPPED} (its warm compile check names the error; no re-run changes a compile error) (the last attempt): {url}"
    if compile_red:
        failed.append(compile_red)
        continue
    if bad and (run.get("status") == "completed" or int(run.get("run_attempt") or 1) >= MAX_ATTEMPTS):
        # "the last attempt": no retry follows, so await-tree-client.sh ends at this check.
        last = " (the last attempt)" if int(run.get("run_attempt") or 1) >= MAX_ATTEMPTS else ""
        failed.append(f"{bad[0]['name']}{last}: {url}")
        continue
    if run.get("status") == "completed":
        continue
    # Preflight, build and publish jobs hold the tree back; a shadow or upload job may queue.
    waiting = [j for j in jobs if j.get("status") in ("queued", "waiting", "pending") and not j.get("runner_name")
               and REQUIRED.match(j.get("name", ""))]
    late = [j for j in waiting if age(j.get("created_at")) >= stall]
    if late:
        j = max(late, key=lambda j: age(j.get("created_at")))
        labels = ",".join(j.get("labels") or []) or "no label"
        stalled.append(f"{j.get('name')} queued {age(j.get('created_at')) // 60} min for {labels}: {url}")
        continue
    if not jobs and age(run.get("created_at")) >= stall:
        stalled.append(f"run pending {age(run.get('created_at')) // 60} min with no job started: {url}")
        continue
    # 2026-11-27: the primary macOS leg of run 46057516735 (tree 8ddb82e1, 03fefcf7) got a runner
    # shutdown 28 min in; build-darwin-fallback published the tree 38 min later, 13 min after
    # NIGHTLY 46057516701 stopped waiting and bundled the older tree of 2bfbcf5a.
    if any(DARWIN_PRIMARY.match(j.get("name", "")) and j.get("conclusion") in ("failure", "timed_out", "cancelled")
           for j in jobs):
        print("rebuilding"); sys.exit(0)
    # CMUX_TUI_TREE_REPORT_COMPILING=1 (await-tree-client.sh with CMUX_TUI_TREE_CLIENT_COMPILING_ENDS=1):
    # "compiling" while a preflight or build job is unfinished, or none is listed yet, so the tree is
    # still a build plus a publish away; "building" once only publishing is left. 2026-11-29: NIGHTLY
    # 46207768934 (48c3f00f) waited the signer's full 240 s at 01:03Z on tree 78556a30, whose
    # artifacts run 46207769022 was still compiling and ended failed at 01:52Z.
    if os.environ.get("CMUX_TUI_TREE_REPORT_COMPILING") == "1":
        pre = [j for j in jobs if PREBUILD.match(j.get("name", ""))]
        if not pre or any(j.get("status") != "completed" for j in pre):
            print("compiling"); sys.exit(0)
    print("building"); sys.exit(0)
# A queued alternate publisher can still finish. Its stall is not proof of terminal failure.
print(("stalled " + stalled[0]) if stalled else ("failed " + failed[0]) if failed else "none")
PY
  rm -rf "$jobs_dir"
}

# Prints who will publish tree <key>, given <candidate>... (the commits whose
# artifacts runs build it, oldest first), one line:
#   building <commit>  an active run of <commit> (a candidate's first, then any
#                      same-key run) is making progress (artifacts_run_progress)
#   rebuilding <commit> as building, while that run rebuilds its failed primary macOS leg
#   compiling <commit>  as building, while that run still compiles (CMUX_TUI_TREE_REPORT_COMPILING=1)
#   stuck <why>        active runs exist, and none of them is making progress: a
#                      build failed on its last retry attempt, or waits for a runner
#                      past CMUX_TUI_TREE_RUNNER_STALL_SECONDS
#   ended              no active run, and a candidate's runs ended
#   none               no active run, and no candidate has a run yet
#   unknown            a runs list or a run's jobs could not be read
# resolve-tree-pending.sh and await-tree-client.sh both read this, so the nightly
# that decides to wait for a tree and the wait itself judge a publisher alike
# (2026-11-18: the resolver took owner 44223233076, whose builds had sat queued with
# no runner since 02:32Z, as a publisher; nightly 44235456054 then waited 45 min on it).
tree_publisher() {
  local key="$1" candidate state progress found scan stuck="" skip="" unknown=false ended=false
  shift
  for candidate in "$@"; do
    state="$(artifacts_runs_state "$candidate")"
    case "$state" in
      active|ended\ *)
        [[ "$state" == active ]] || ended=true
        progress="$(artifacts_run_progress "$candidate")"
        case "$progress" in
          building|rebuilding|compiling) echo "$progress $candidate"; return 0 ;;
          unknown) unknown=true ;;
          # The first read observed an active run; preserve it across list lag.
          none) [[ "$state" != active ]] || { echo "building $candidate"; return 0; } ;;
          *) stuck="the run of ${candidate:0:12} is $progress"; skip="$skip $candidate" ;;
        esac ;;
      unknown) unknown=true ;;
    esac
  done
  if [[ "$unknown" == true ]]; then echo unknown; return 0; fi
  # Inspect alternatives within a finite bound. An incomplete scan cannot prove
  # that no publisher can finish the tree.
  for ((scan = 0; scan < 20; scan++)); do
    found="$(CMUX_TUI_TREE_SKIP_PUBLISHERS="$skip" active_publisher_for_key "$key")"
    case "$found" in
      unknown) echo unknown; return 0 ;;
      "") break ;;
      *)
        progress="$(artifacts_run_progress "$found")"
        case "$progress" in
          rebuilding|compiling) echo "$progress $found"; return 0 ;;
          building|none) echo "building $found"; return 0 ;;
          unknown) echo unknown; return 0 ;;
          *) stuck="the run of ${found:0:12} is $progress"; skip="$skip $found" ;;
        esac ;;
    esac
  done
  if (( scan >= 20 )); then echo unknown
  elif [[ -n "$stuck" ]]; then echo "stuck $stuck"
  elif [[ "$ended" == true ]]; then echo ended
  else echo none
  fi
}

# Succeeds when every cmux-tui artifacts run of <sha> ended because it was coalesced: its coalesce
# job (base-coalesce.yml, "coalesce / coalesce") succeeded and its tree preflight was skipped, so it
# built and published nothing by design (cmux-tui-artifacts.yml builds one feat-cmux-next tree per
# window). Such a run may end cancelled as well as success: its "keep the feat-cmux-next channel"
# job shares a concurrency group with the next push's, and GitHub cancels the pending one (run
# 46270917871 at dff8aab4, 2026-11-29 14:06Z: coalesced, ended cancelled, and the tip's same-tree
# cmux-tui went red). Fails on any other run, or when a runs or jobs list is unreadable.
artifacts_runs_coalesced() {
  local sha="$1" api runs ids id jobs
  api="${GITHUB_API_URL:-https://api.github.com}/repos/${GITHUB_REPOSITORY:-manaflow-ai/cmux}"
  runs="$(github_get "$api/actions/workflows/cmux-tui-artifacts.yml/runs?head_sha=$sha&per_page=20")" || return 1
  ids="$(python3 -c '
import json, sys
runs = json.loads(sys.stdin.read())["workflow_runs"]
if not runs or any(r.get("status") != "completed" or r.get("conclusion") not in ("success", "cancelled") for r in runs):
    sys.exit(1)
for r in runs:
    print(int(r["id"]))
' < <(printf '%s\n' "$runs") 2>/dev/null)" || return 1
  while read -r id; do
    jobs="$(github_get "$api/actions/runs/$id/jobs?filter=latest&per_page=100")" || return 1
    python3 -c '
import json, sys
jobs = json.loads(sys.stdin.read())["jobs"]
coalesce = [j.get("conclusion") for j in jobs if j.get("name") == "coalesce" or str(j.get("name")).startswith("coalesce /")]
preflight = [j.get("conclusion") for j in jobs if j.get("name") == "cmux-tui tree preflight"]
sys.exit(0 if "success" in coalesce and preflight and all(c == "skipped" for c in preflight) else 1)
' < <(printf '%s\n' "$jobs") 2>/dev/null || return 1
  done < <(printf '%s\n' "$ids")
}

# Prints the newer head of the pushed branch (GITHUB_REF) when <sha> was
# superseded: every artifacts run for it ended cancelled or skipped (success
# without publishing) and the branch head has moved. Prints nothing otherwise,
# including when the head cannot be read (a failure then stays a failure).
superseded_by() {
  local sha="$1" state="$2" branch head
  [[ "$state" == ended\ * ]] || return 0
  # Any other conclusion (failure, timed_out, ...) is a real failure.
  python3 -c '
import re, sys
parts = sys.argv[1][len("ended "):].split(", ")
sys.exit(0 if parts and all(re.match(r"(cancelled|success): ", p) for p in parts) else 1)
' "$state" || return 0
  [[ "${GITHUB_REF:-}" == refs/heads/* ]] || return 0
  branch="${GITHUB_REF#refs/heads/}"
  head="$(github_get "${GITHUB_API_URL:-https://api.github.com}/repos/${GITHUB_REPOSITORY:-manaflow-ai/cmux}/git/ref/heads/$branch" \
    | python3 -c 'import json,sys; print(json.load(sys.stdin)["object"]["sha"])' 2>/dev/null)" || return 0
  [[ "$head" =~ ^[0-9a-f]{40}$ && "$head" != "$sha" ]] && echo "$head"
  return 0
}

# The GitHub token for dispatch: GH_TOKEN, else the authenticated gh CLI.
github_token() {
  if [[ -n "${GH_TOKEN:-}" ]]; then printf '%s\n' "$GH_TOKEN"; return 0; fi
  command -v gh >/dev/null 2>&1 && gh auth token 2>/dev/null
}

# Prints the head_sha of an active (not completed) cmux-tui artifacts run whose
# commit has tree <key>, nothing when the runs list has none, or "unknown" when
# the runs list cannot be read (rate limit, network, an unparsable body) or the
# fetch deadline passed before every run commit was compared: a caller that
# fails fast on "no publisher" must not read an unread run as none.
# Run commits missing locally are fetched together, by exact SHA (no tags, no
# ref listing), and in a shallow or partial clone with depth 1 and no blobs: the
# key reads only trees. A depth-1 fetch with blobs is the whole source tree
# (about 560 MB) per run, and a burst of lane-branch pushes lists up to 50
# active runs, so one fetch per run held cmux-next path routing past its limit
# (2026-10-27). A full clone stays full (no depth) and complete (no filter).
# All fetches share CMUX_TUI_TREE_RUN_FETCH_SECONDS (default 60); runs on the
# cmux-next branches are compared first. A commit no remote serves is skipped;
# one the deadline cut off is unread. Presence checks never lazy-fetch (a
# partial clone would otherwise fetch each missing commit outside the deadline).
active_publisher_for_key() {
  local key="$1" body candidate fetch_args=() candidates=() missing=() unread=0 deadline left
  local budget="${CMUX_TUI_TREE_RUN_FETCH_SECONDS:-60}" public
  [[ "$budget" =~ ^(0|[1-9][0-9]*)$ ]] || budget=60
  public="${CMUX_TUI_PUBLIC_GIT_URL:-https://github.com/${GITHUB_REPOSITORY:-manaflow-ai/cmux}.git}"
  body="$(github_get "${GITHUB_API_URL:-https://api.github.com}/repos/${GITHUB_REPOSITORY:-manaflow-ai/cmux}/actions/workflows/cmux-tui-artifacts.yml/runs?per_page=50")" || {
    echo "note: could not list cmux-tui artifacts runs (rate limit or network): a same-tree run is unknown" >&2; echo unknown; return 0; }
  python3 -c '
import json, sys
runs = json.loads(sys.stdin.read())["workflow_runs"]
assert isinstance(runs, list) and all(isinstance(r, dict) and isinstance(r.get("status"), str) for r in runs)
' < <(printf '%s\n' "$body") 2>/dev/null || {
    echo "note: the cmux-tui artifacts runs list is unreadable: a same-tree run is unknown" >&2; echo unknown; return 0; }
  # Depth 1 only in a shallow checkout: in a full clone --depth writes
  # .git/shallow and truncates history for every worktree sharing it. The blob
  # filter likewise only where history is already incomplete (shallow or partial).
  if [[ "$(git -C "$repo_root" rev-parse --is-shallow-repository)" == true ]]; then
    fetch_args=(--depth=1 --filter=blob:none)
  elif [[ -n "$(git -C "$repo_root" config --get extensions.partialclone 2>/dev/null)" ]]; then
    fetch_args=(--filter=blob:none)
  fi
  while read -r candidate; do
    [[ "$candidate" =~ ^[0-9a-f]{40}$ ]] || continue
    candidates+=("$candidate")
    GIT_NO_LAZY_FETCH=1 git -C "$repo_root" cat-file -e "$candidate^{commit}" 2>/dev/null || missing+=("$candidate")
  done < <(python3 -c '
import json, sys
try:
    runs = json.loads(sys.stdin.read()).get("workflow_runs", [])
except Exception:
    runs = []
skip = set(sys.argv[1].split())
active = [r for r in runs if r.get("status") != "completed" and r.get("head_sha") not in skip]
# The cmux-next branches publish the trees other runs wait for: compare them first.
active.sort(key=lambda r: r.get("head_branch") not in ("feat-cmux-next", "feat-cmux-next-acpmux"))
seen = set()
for run in active:
    sha = run.get("head_sha", "")
    if sha not in seen:
        seen.add(sha)
        print(sha)
' "${CMUX_TUI_TREE_SKIP_PUBLISHERS:-}" < <(printf '%s\n' "$body"))
  (( ${#candidates[@]} > 0 )) || return 0
  deadline=$(( $(date +%s) + budget ))
  if (( ${#missing[@]} > 0 )); then
    # One fetch for all of them from origin, then from the public repository (a
    # fleet step's origin may be a local warm checkout or the controller's depot,
    # which lack other commits; 2026-10-25: a same-tree run went unseen).
    bounded_run_fetch "$deadline" origin "${missing[@]}" \
      || bounded_run_fetch "$deadline" "$public" "${missing[@]}" || true
  fi
  for candidate in "${candidates[@]}"; do
    if ! GIT_NO_LAZY_FETCH=1 git -C "$repo_root" cat-file -e "$candidate^{commit}" 2>/dev/null; then
      # A batch fails as a whole when one commit is gone; fetch the rest alone.
      if ! bounded_run_fetch "$deadline" origin "$candidate" \
        && ! bounded_run_fetch "$deadline" "$public" "$candidate"; then
        # Cut off by the deadline (or no limiter): unread, not absent.
        if (( $(date +%s) >= deadline )) || ! command -v perl >/dev/null 2>&1; then unread=$((unread + 1))
        else echo "note: cannot read active run commit ${candidate:0:12} to compare its tree" >&2; fi
        continue
      fi
    fi
    if [[ "$(tree_key "$candidate" 2>/dev/null)" == "$key" ]]; then echo "$candidate"; return 0; fi
  done
  if (( unread > 0 )); then
    echo "note: $unread active run commits were not fetched within ${budget}s: a same-tree run is unknown" >&2
    echo unknown
  fi
  return 0
}

# bounded_run_fetch <deadline> <remote> <sha>...: fetches exactly those
# commits (fetch_args from the caller), no tags, no submodules and no
# FETCH_HEAD, stopped at <deadline> (epoch seconds): SIGTERM like timeout(1),
# so git removes its lock files, then SIGKILL 2 s later. perl does the timing
# (it ships with macOS and with git on Linux; timeout(1) does not ship with
# macOS). Without perl nothing is fetched: an unbounded fetch is what this replaces.
bounded_run_fetch() {
  local deadline="$1" remote="$2" left
  shift 2
  left=$(( deadline - $(date +%s) ))
  (( left > 0 )) || return 1
  command -v perl >/dev/null 2>&1 || return 1
  # The fetch runs in its own process group, and the whole group is signalled
  # (a transport helper outlives git otherwise); it writes to no caller's pipe.
  perl -e 'my $t = shift; my $pid = fork; defined $pid or exit 125;
    if (!$pid) { setpgrp 0, 0; exec @ARGV or exit 127 }
    $SIG{ALRM} = sub { kill "TERM", -$pid; for (1 .. 20) { last if waitpid($pid, 1) > 0; select undef, undef, undef, 0.1 }
      kill "KILL", -$pid; waitpid $pid, 0; exit 124 };
    alarm $t; waitpid $pid, 0; my $rc = $?; alarm 0; kill "KILL", -$pid;
    exit(($rc & 127) ? 128 + ($rc & 127) : $rc >> 8)' "$left" \
    git -C "$repo_root" fetch -q --no-tags --no-recurse-submodules --no-write-fetch-head \
    ${fetch_args[@]+"${fetch_args[@]}"} "$remote" "$@" </dev/null >/dev/null 2>&1
}

# ensure_tree_publisher <key> <sha> [fallback]: with CMUX_TUI_TREE_DISPATCH=1,
# report a missing tree for a trusted feat-cmux-next publication. Synthetic
# merge refs and helper branches are never created by this script.
ensure_tree_publisher() {
  local key="$1" sha="$2" current state
  tree_publisher_sha=""
  tree_publisher_action=none
  [[ "${CMUX_TUI_TREE_DISPATCH:-}" == 1 ]] || return 0
  [[ "$sha" =~ ^[0-9a-f]{40}$ ]] || { echo "warning: no commit to publish tree $key; not dispatching" >&2; return 0; }
  state="$(artifacts_runs_state "$sha")"
  if [[ "$state" == active ]]; then
    echo "cmux-tui tree $key: an artifacts run for $sha is active; not dispatching" >&2
    tree_publisher_sha="$sha"; tree_publisher_action=active; return 0
  fi
  current="$(active_publisher_for_key "$key")"
  if [[ -n "$current" && "$current" != unknown ]]; then
    echo "cmux-tui tree $key: active artifacts run for $current has the same tree; not dispatching" >&2
    tree_publisher_sha="$current"; tree_publisher_action=active; return 0
  fi
  echo "warning: tree $key has no active trusted publisher; re-run after feat-cmux-next publishes it or use a local build (CMUX_NEXT_TUI_BIN=<path>)" >&2
  await_outside_publisher "$key" "$sha"
  # Not every active run could be compared (and the wait, if any, found none):
  # unknown, never a SHA and never "no publisher".
  [[ "$current" == unknown && "$tree_publisher_action" == none ]] && tree_publisher_action=unknown
  return 0
}

# await_outside_publisher <key> <sha>: waits briefly for a trusted publication
# already in flight. No PR context creates a helper ref or dispatches a
# credentialed artifacts workflow.
await_outside_publisher() {
  local key="$1" sha="$2" current
  local wait="${CMUX_TUI_TREE_PUBLISHER_WAIT_SECONDS:-90}" poll="${CMUX_TUI_TREE_PUBLISHER_POLL_SECONDS:-10}" started
  # Only a pull request has that publisher. A scheduled DEV run
  # (workflow_dispatch) looks once for its push's run or a same-tree run: that
  # run started before the dispatch, and dev-daily-tree-wait does the waiting.
  # Other callers have their own waits.
  case "${GITHUB_EVENT_NAME:-}" in
    pull_request) ;;
    workflow_dispatch) wait=0 ;;
    *) return 0 ;;
  esac
  [[ "$wait" =~ ^[0-9]+$ && "$poll" =~ ^[0-9]+$ ]] || { echo "warning: CMUX_TUI_TREE_PUBLISHER_WAIT_SECONDS and _POLL_SECONDS must be whole seconds" >&2; return 0; }
  [[ "${GITHUB_EVENT_NAME:-}" != pull_request ]] \
    || echo "cmux-tui tree $key: waiting up to ${wait}s for an active trusted publisher" >&2
  # `date +%s`, not $SECONDS: the tests run this wait on a virtual clock (tests/lib/fake-clock.sh).
  started="$(date +%s)"
  while :; do
    if [[ "$(artifacts_runs_state "$sha")" == active ]]; then
      echo "cmux-tui tree $key: an artifacts run for $sha started; deferring to it" >&2
      tree_publisher_sha="$sha"; tree_publisher_action=active; return 0
    fi
    current="$(active_publisher_for_key "$key")"
    if [[ -n "$current" && "$current" != unknown ]]; then
      echo "cmux-tui tree $key: active artifacts run for $current has the same tree; deferring to it" >&2
      tree_publisher_sha="$current"; tree_publisher_action=active; return 0
    fi
    # The last look could not compare every active run (fetch budget, API):
    # unknown, not "no publisher" (probe_checkout_tree defers on it).
    if [[ "$current" == unknown ]]; then tree_publisher_action=unknown; else tree_publisher_action=none; fi
    (( $(date +%s) - started + poll <= wait )) || break
    sleep "$poll"
  done
  echo "warning: no artifacts run for tree $key started within ${wait}s; tree $key has no publisher" >&2
}

# Exits 1 with the reason when no cmux-tui artifacts run will publish tree <key>.
fail_unpublishable_tree() {
  local key="$1" sha="$2" state="$3" elapsed="$4"
  {
    echo "error: no cmux-tui artifacts run will publish tree $key (checked after ${elapsed}s, not the full wait)."
    case "$state" in
      none)
        echo "  no cmux-tui artifacts run exists for $sha." ;;
      *success*)
        echo "  The runs for $sha ended without publishing it: ${state#ended }."
        echo "  A run that finds a newer branch head skips the build: this commit was superseded." ;;
      *)
        echo "  The runs for $sha ended without publishing it: ${state#ended }." ;;
    esac
    echo "  A superseded commit needs no tree; the newest push publishes its own."
    echo "  For a missing PR tree, land the reviewed change, then re-run after a trusted feat-cmux-next publication."
    echo "  Or bundle a local build with CMUX_NEXT_TUI_BIN=<path>."
  } >&2
  exit 1
}

# report_tree_miss <key>: one stderr line for a miss of this checkout's tree:
# the nearest published tree in the last CMUX_TUI_TREE_NEAREST_COMMITS (default
# 30) commits of HEAD, or none. Informational only: the nearest tree is built
# from different cmux-tui source and is never used as a fallback binary.
# Best effort: a lookup error only shortens the search.
report_tree_miss() {
  local key="$1" limit="${CMUX_TUI_TREE_NEAREST_COMMITS:-30}" rev candidate back=0 seen=" " head nearest=""
  [[ "$limit" =~ ^[1-9][0-9]*$ ]] || limit=30
  head="$(git -C "$repo_root" rev-parse HEAD 2>/dev/null)" || head=unknown
  while read -r rev; do
    candidate="$(tree_key "$rev" 2>/dev/null)" || { back=$((back + 1)); continue; }
    if [[ "$candidate" != "$key" && "$seen" != *" $candidate "* ]]; then
      seen+="$candidate "
      if tree_published "$candidate"; then
        nearest="$candidate from ${rev:0:12} ($back commits back, cmux-tui source differs)"
        break
      fi
    fi
    back=$((back + 1))
  done < <(git -C "$repo_root" rev-list --date-order --max-count="$limit" HEAD 2>/dev/null || true)
  echo "no published cmux-tui tree for $key (head ${head:0:12}); nearest published tree: ${nearest:-none in the last $limit commits}" >&2
}

# Read the preferred key, then the exact historical keys of this commit.
# The compatibility list contains only git-produced hex object IDs.
read_tree_digest() {
  local key="$1" out="$2" legacy="${3:-}" candidate url
  for candidate in "$key" $legacy; do
    [[ "$candidate" =~ ^[0-9a-f]{40}$ ]] || return 1
    url="$BASE/tree/$candidate/$(tree_asset).sha256"
    if curl -fsSL --proto '=https' --connect-timeout 20 --max-time 60 -o "$out" "$url?t=$(date +%s)" 2>/dev/null; then
      published_key="$candidate"
      sha_url="$url"
      return 0
    fi
  done
  return 1
}

# Downloads the published sha256 file of tree <key> to <file>, waiting up to
# CMUX_TUI_TREE_WAIT_SECONDS while the artifacts workflow publishes it. With
# CMUX_TUI_TREE_PUBLISHER_SHA and GH_TOKEN set, it fails fast when two run
# checks in a row find no active artifacts run for that commit.
# Waits until tree <key> (v2) or <legacy> (the v2-legacy key of the same commit) is
# published, writes its sha256 file to <out>, and sets published_key to the
# key that was found and published to its sha256.
wait_for_tree() {
  local key="$1" out="$2" legacy="${3:-}" sha_url wait_seconds poll_seconds started elapsed
  local publisher="${CMUX_TUI_TREE_PUBLISHER_SHA:-}" check_seconds next_check=0 ended_checks=0 state="" active_cap extended=false
  sha_url="$BASE/tree/$key/$(tree_asset).sha256"
  published_key="$key"
  wait_seconds="${CMUX_TUI_TREE_WAIT_SECONDS:-2700}"
  poll_seconds="${CMUX_TUI_TREE_POLL_SECONDS:-30}"
  check_seconds="${CMUX_TUI_TREE_RUN_CHECK_SECONDS:-300}"
  # While the publisher's own artifacts run (or another commit's run for the same tree) is still
  # queued or running, the wait goes on past CMUX_TUI_TREE_WAIT_SECONDS up to this cap (2026-10-13: a side-branch run sat 70 min behind the
  # branch's previous run in its concurrency group and a fleet build gave up at 45 min, 36 min
  # before the tree was published).
  # Default 7200 s off CI (the fleet); 0 in GitHub Actions, whose jobs keep their own bounded
  # wait and timeout. Never for a caller that does not wait (CMUX_TUI_TREE_WAIT_SECONDS=0): until
  # 2026-10-29 the 0 of the fleet suite lanes became 7200 s whenever the commit's artifacts run was
  # active, and a suite step held its Mac for up to two hours running nothing (step 31482fc9e743
  # waited 7184 s, 036f288649bf 3065 s until it was cancelled).
  if [[ -n "${GITHUB_ACTIONS:-}" ]]; then active_cap="${CMUX_TUI_TREE_ACTIVE_WAIT_SECONDS:-0}"
  else active_cap="${CMUX_TUI_TREE_ACTIVE_WAIT_SECONDS:-7200}"; fi
  [[ "$wait_seconds" =~ ^[0-9]+$ && "$poll_seconds" =~ ^[1-9][0-9]*$ && "$check_seconds" =~ ^[1-9][0-9]*$ && "$active_cap" =~ ^[0-9]+$ ]] || {
    echo "error: CMUX_TUI_TREE_WAIT_SECONDS, CMUX_TUI_TREE_POLL_SECONDS, CMUX_TUI_TREE_RUN_CHECK_SECONDS and CMUX_TUI_TREE_ACTIVE_WAIT_SECONDS must be whole seconds" >&2; exit 2; }
  # The checkout itself is the publisher when it has this tree: its push run publishes the key, so
  # its run state decides (fail fast when it ended without publishing, wait on while it is active).
  # Not for a pull request: its merge commit has no runs of its own.
  if [[ -z "$publisher" && "${GITHUB_EVENT_NAME:-}" != pull_request* && "$(tree_key HEAD 2>/dev/null)" == "$key" ]]; then
    publisher="$(git -C "$repo_root" rev-parse HEAD 2>/dev/null || true)"
  fi
  if [[ -n "$publisher" ]]; then
    if [[ ! "$publisher" =~ ^[0-9a-f]{40}$ ]]; then
      echo "note: run check off (the publisher must be a 40-hex sha)" >&2
      publisher=""
    elif [[ "$(tree_key "$publisher" 2>/dev/null)" != "$key" ]]; then
      echo "note: run check off: $publisher does not have tree $key" >&2
      publisher=""
    fi
  fi
  if [[ -n "$publisher" ]] && (( wait_seconds > 0 )); then
    if [[ -n "${GH_TOKEN:-}" ]]; then echo "cmux-tui run check reads the GitHub API with a token" >&2
    else echo "cmux-tui run check reads the GitHub API without a token (60 requests an hour per address); a rate limit reads as no run" >&2; fi
  fi
  started="$(date +%s)"
  local dispatched=false reported=false dispatch_sha
  # The query string bypasses a cached 404 at the CDN edge.
  until read_tree_digest "$key" "$out" "$legacy"; do
    elapsed=$(( $(date +%s) - started ))
    if [[ "$reported" == false ]]; then
      reported=true
      report_tree_miss "$key"
      if (( wait_seconds == 0 )); then
        echo "next: not waiting (CMUX_TUI_TREE_WAIT_SECONDS=0 looks once)" >&2
      elif [[ "${CMUX_TUI_TREE_DISPATCH:-}" != 1 ]]; then
        echo "next: no dispatch (CMUX_TUI_TREE_DISPATCH unset); waiting up to ${wait_seconds}s for a push run, or bundle a local build with CMUX_NEXT_TUI_BIN=<path>" >&2
      fi
    fi
    if [[ "$dispatched" == false && "${CMUX_TUI_TREE_DISPATCH:-}" == 1 ]]; then
      dispatched=true
      dispatch_sha="${CMUX_TUI_TREE_PUBLISHER_SHA:-}"
      if [[ -z "$dispatch_sha" && "$(tree_key HEAD 2>/dev/null)" == "$key" ]]; then
        dispatch_sha="$(git -C "$repo_root" rev-parse HEAD)"
      fi
      ensure_tree_publisher "$key" "$dispatch_sha"
      case "$tree_publisher_action" in
        dispatched) echo "next: dispatching one cmux-tui-artifacts run for ${tree_publisher_sha:0:12} (CMUX_TUI_TREE_DISPATCH=1); waiting up to ${wait_seconds}s" >&2 ;;
        active) echo "next: an artifacts run for this tree is active; waiting up to ${wait_seconds}s" >&2 ;;
        *) echo "next: no publisher could be started (see the warning above); waiting up to ${wait_seconds}s for a push run, or bundle a local build with CMUX_NEXT_TUI_BIN=<path>" >&2 ;;
      esac
      # Fail fast on the runs of the commit that will publish the key.
      if [[ -z "$publisher" && -n "$tree_publisher_sha" && -n "${GH_TOKEN:-}" ]]; then
        publisher="$tree_publisher_sha"
      fi
    fi
    # A caller that does not wait reads no run state: nothing would wait on it.
    if [[ -n "$publisher" ]] && (( wait_seconds > 0 && elapsed >= next_check )); then
      next_check=$(( elapsed + check_seconds ))
      state="$(artifacts_runs_state "$publisher")"
      case "$state" in
        active|unknown) ended_checks=0 ;;
        *)
          # Another commit's active run for the same tree will publish it (a merge train tip, a
          # same-key build): that counts as active, not as a run that ended without publishing.
          # An unreadable runs list keeps waiting (bounded), like an unknown state above.
          case "$(active_publisher_for_key "$key")" in
            unknown) state=unknown; ended_checks=0 ;;
            "") ended_checks=$(( ended_checks + 1 )) ;;
            *) state=active; ended_checks=0 ;;
          esac ;;
      esac
      echo "cmux-tui artifacts runs for $publisher: $state" >&2
      # Two checks in a row: a failed publish requeues its run, and a new
      # push's run can appear a moment after the push.
      if (( ended_checks >= 2 )); then
        # `wait` (CMUX_TUI_TREE_ALLOW_SUPERSEDED=1) returns for a superseded
        # commit instead of failing; fetch and resolve-commit still fail.
        if [[ "${CMUX_TUI_TREE_ALLOW_SUPERSEDED:-}" == 1 ]]; then
          tree_superseded_by="$(superseded_by "$publisher" "$state")"
          [[ -n "$tree_superseded_by" ]] && return 0
        fi
        fail_unpublishable_tree "$key" "$publisher" "$state" "$elapsed"
      fi
    fi
    if (( wait_seconds == 0 )); then
      echo "error: cmux-tui for this checkout's tree $key is not published ($sha_url); CMUX_TUI_TREE_WAIT_SECONDS=0 does not wait for it." >&2
      exit 1
    elif (( elapsed >= wait_seconds )) && [[ "$state" == active ]] && (( elapsed < active_cap )); then
      if [[ "$extended" == false ]]; then
        extended=true
        echo "note: the cmux-tui artifacts run for ${publisher:0:12} is still queued or running; waiting on, up to ${active_cap}s in all" >&2
      fi
    elif (( elapsed >= wait_seconds )); then
      {
        echo "error: cmux-tui for this checkout's tree $key is not published after $((elapsed / 60)) min ($sha_url)."
        echo "  The cmux-tui artifacts workflow publishes a tree after its build and cmux_next_ daemon tests pass"
        echo "  on a trusted pushed commit of feat-cmux-next or feat-cmux-next-acpmux."
        echo "  Check its runs: https://github.com/manaflow-ai/cmux/actions/workflows/cmux-tui-artifacts.yml"
        echo "  This tree has no artifact yet; re-run after a trusted feat-cmux-next publication."
        echo "  Only coalesced window runs publish: a 'success' artifacts run at a commit may just be superseded,"
        echo "  so check the sha256 URL above, not the run's conclusion. A run started at a branch head (a dispatch"
        echo "  at a pull request) needs that head's tree published: base the branch on a commit whose tree is."
        echo "  A fleet app build can bundle its own daemon without publishing the PR tree."
        echo "  A pull request checks its merge with the base; do not publish a synthetic merge commit from the PR context."
        echo "  When the last trusted run for this tree failed, rerun it from feat-cmux-next."
        echo "  Or bundle a local build: CMUX_NEXT_TUI_BIN=<path>. No older binary is used instead."
      } >&2
      exit 1
    fi
    echo "waiting for the same-tree cmux-tui $key (${elapsed}s of ${wait_seconds}s): $sha_url is not published yet;" \
      "the cmux-tui artifacts workflow publishes it after the build and cmux_next_ tests pass" >&2
    sleep "$poll_seconds"
  done
  published="$(awk 'NR==1{print $1}' "$out")"
  [[ "$published" =~ ^[0-9a-f]{64}$ ]] || { echo "error: $sha_url is not a sha256 file" >&2; exit 1; }
}

# Pull-request checks use a synthetic merge commit. When the merge does not
# change cmux-tui or either Ghostty gitlink, its tree key is exactly the first
# parent (the base branch) key. Keep that base key explicit in the log and wait
# for its publication instead of treating the PR as an unpublished tree.
pull_request_base_key() {
  [[ "${GITHUB_EVENT_NAME:-}" == "pull_request" ]] || return 1
  local base_rev=""
  if git -C "$repo_root" rev-parse --verify -q HEAD^1 >/dev/null; then
    base_rev="HEAD^1"
  elif [[ "${GITHUB_BASE_SHA:-}" =~ ^[0-9a-f]{40}$ ]]; then
    base_rev="$GITHUB_BASE_SHA"
  else
    return 1
  fi
  tree_key "$base_rev"
}

# On a developer checkout, waiting is pointless when the last commit that
# changed the binary's inputs is on no remote branch: nothing will publish
# it. CI and fleet checkouts may lack remote-tracking refs, so they wait.
# Local remote-tracking refs can be stale (an `nx-remote --ref` tree fetches
# its commit by SHA into a host mirror), so before refusing, the branch heads
# origin has now are checked too.
refuse_unpushed_source() {
  [[ -n "${GITHUB_ACTIONS:-}" || -n "${CI_JOB_DIR:-}" ]] && return 0
  # An explicit CMUX_TUI_TREE_KEY names a published tree to bundle: nothing waits on this commit being published.
  [[ -n "${CMUX_TUI_TREE_KEY:-}" ]] && return 0
  [[ "$(git -C "$repo_root" rev-parse --is-shallow-repository 2>/dev/null)" == false ]] || return 0
  [[ -n "$(git -C "$repo_root" for-each-ref --count=1 refs/remotes 2>/dev/null)" ]] || return 0
  local last
  last="$(git -C "$repo_root" rev-list -1 HEAD -- cmux-tui ghostty-next 2>/dev/null)" || return 0
  [[ -n "$last" ]] || return 0
  [[ -n "$(git -C "$repo_root" branch -r --contains "$last" 2>/dev/null | head -n 1)" ]] && return 0
  on_origin_branch "$last" && return 0
  {
    echo "error: commit $last, the last change to cmux-tui or ghostty-next here, is on no remote branch,"
    echo "  so no workflow will publish its cmux-tui. Land the reviewed change for trusted publication,"
    echo "  or bundle a local build with CMUX_NEXT_TUI_BIN=<path>."
  } >&2
  exit 1
}

# True when a branch head on origin now (git ls-remote, no fetch) contains
# <commit>. Only commits this clone already has count, and no head is looked up
# by id: in a partial clone each lookup of a commit the clone lacks starts a
# lazy fetch, and origin has thousands of heads (a per-head `cat-file -e` loop
# took 111 min). One local walk lists the descendants of <commit> reachable from
# the local refs and HEAD; a head counts when it is one of them (or <commit>
# itself). The publishing branches are checked first. When origin cannot be
# reached or the walk fails the answer is false: the local refs decide, as before.
on_origin_branch() {
  local commit="$1" heads descendants branch sha
  heads="$(git -C "$repo_root" ls-remote --heads origin 2>/dev/null)" || return 1
  descendants="$(git -C "$repo_root" rev-list --ancestry-path "^$commit" --all HEAD 2>/dev/null)" || return 1
  descendants+=$'\n'"$commit"
  for branch in feat-cmux-next feat-cmux-next-acpmux; do
    sha="$(awk -v ref="refs/heads/$branch" '$2 == ref { print $1 }' < <(printf '%s\n' "$heads"))"
    [[ "$sha" =~ ^[0-9a-f]{40}$ ]] && grep -qxF "$sha" < <(printf '%s\n' "$descendants") && return 0
  done
  [[ -n "$heads" ]] || return 1
  # Full SHAs only on both sides: an empty line must never match.
  awk 'NR == FNR { if ($1 ~ /^[0-9a-f]{40}$/) local_desc[$1]; next }
    $1 ~ /^[0-9a-f]{40}$/ && ($1 in local_desc) { found = 1; exit } END { exit !found }' \
    <(printf '%s\n' "$descendants") <(printf '%s\n' "$heads")
}

# True when <binary> reports a build commit whose tree key is this
# checkout's: the fleet compiled it from this source.
local_build_matches() {
  local binary="$1" commit built_key head_key
  [[ -n "$binary" && -x "$binary" ]] || return 1
  commit="$("$binary" --version 2>/dev/null | head -n 1 | sed -n 's/.*(\([0-9a-f]\{40\}\).*/\1/p')"
  [[ -n "$commit" ]] || return 1
  # A missing object, partial clone or failed key process is a cache miss.
  # Comparing substitutions directly accepted two empty (failed) keys.
  built_key="$(tree_key "$commit" 2>/dev/null)" || return 1
  head_key="$(tree_key HEAD)" || return 1
  [[ "$built_key" =~ ^[0-9a-f]{40}$ && "$head_key" == "$built_key" ]]
}

# Fetches a companion binary of tree <key> into <dir>: cmux-tui-<artifact>-<target>
# (app-host -> cmux-app-host, cloud-server -> cmux-cloud-plugin, browser-host ->
# cmux-browser-host, host -> cmux-tui-host, holder -> cmux-holder, agent-screen-detection ->
# cmux-agent-screen-detection, launch-preread -> cmux-launch-preread) that
# the commit named by
# <dir>/source.json published in its attested commit-addressed manifest. Records its
# sha256, or `none` when that build published none, in <dir>/<file>.sha256.
fetch_tree_companion() {
  local key="$1" dir="$2" artifact="$3" file="$4" state owner want temp asset
  local manifest="${5:-}" manifest_owner="${6:-}"
  state="$dir/$file.sha256"
  asset="cmux-tui-$artifact-$TARGET"
  if [[ -f "$state" ]]; then
    want="$(cat "$state")"
    if [[ "$want" == none ]] || [[ -f "$dir/$file" && "$(sha256_of "$dir/$file")" == "$want" ]]; then
      return 0
    fi
  fi
  owner="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("commit") or "")' "$dir/source.json" 2>/dev/null || true)"
  if [[ ! "$owner" =~ ^[0-9a-f]{40}$ ]]; then
    echo "warning: tree $key names no source commit, so its $file is unknown; bundling none" >&2
    return 0
  fi
  temp="$(mktemp -d "$dir/.$artifact.XXXXXX")"
  if [[ -n "$manifest" ]]; then
    [[ "$manifest_owner" == "$owner" ]] || {
      rm -rf "$temp"; echo "error: tree $key source changed during companion fetch" >&2; exit 1; }
  else
    manifest="$temp/manifest.json"
    download "$BASE/$owner/manifest.json" "$manifest" || {
      rm -rf "$temp"; echo "error: could not download $BASE/$owner/manifest.json" >&2; exit 1; }
  fi
  want="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["binaries"].get(sys.argv[2]) or "none")' "$manifest" "$asset")"
  if [[ "$want" == none ]]; then
    rm -rf "$temp"
    rm -f "$dir/$file"
    printf 'none\n' > "$state"
    echo "note: ${owner:0:12} published no $file for tree $key"
    return 0
  fi
  [[ "$want" =~ ^[0-9a-f]{64}$ ]] || { rm -rf "$temp"; echo "error: $BASE/$owner/manifest.json has a malformed $file sha256" >&2; exit 1; }
  download "$BASE/$owner/$asset" "$temp/$file" || {
    rm -rf "$temp"; echo "error: could not download $BASE/$owner/$asset" >&2; exit 1; }
  [[ "$(sha256_of "$temp/$file")" == "$want" ]] || {
    rm -rf "$temp"; echo "error: $BASE/$owner/$asset does not match its manifest" >&2; exit 1; }
  chmod 755 "$temp/$file"
  # Rename into place: a rewritten Mach-O keeps a stale code signature.
  mv -f "$temp/$file" "$dir/$file"
  rm -rf "$temp"
  printf '%s\n' "$want" > "$state"
  echo "fetched same-tree $file $key to $dir/$file"
}

# Windows: the per-terminal host the daemon spawns beside itself (cx-1vlzr),
# tree object cmux-tui-host-<target>.exe, fetched as cmux-tui-host.exe next to
# cmux-tui.exe and checked against the tree's published .sha256 like the
# daemon. A tree published before the host has none: the daemon then re-execs
# itself as the host (slower terminal creation, still correct).
fetch_tree_windows_host() {
  local key="$1" dir="$2" file=cmux-tui-host.exe asset url want temp
  asset="cmux-tui-host-$TARGET.exe"
  url="$BASE/tree/$key/$asset"
  if [[ -f "$dir/$file.sha256" ]]; then
    want="$(cat "$dir/$file.sha256")"
    if [[ "$want" == none ]] || [[ -f "$dir/$file" && "$(sha256_of "$dir/$file")" == "$want" ]]; then
      return 0
    fi
  fi
  temp="$(mktemp -d "$dir/.host.XXXXXX")"
  if ! download "$url.sha256" "$temp/sha256" 2>/dev/null; then
    rm -rf "$temp"
    rm -f "$dir/$file"
    printf 'none\n' > "$dir/$file.sha256"
    echo "note: tree $key published no $file; terminals start through cmux-tui.exe (slower)"
    return 0
  fi
  want="$(awk 'NR==1 {print $1}' "$temp/sha256")"
  [[ "$want" =~ ^[0-9a-f]{64}$ ]] || { rm -rf "$temp"; echo "error: $url.sha256 is not a sha256 file" >&2; exit 1; }
  download "$url" "$temp/$file" || { rm -rf "$temp"; echo "error: could not download $url" >&2; exit 1; }
  [[ "$(sha256_of "$temp/$file")" == "$want" ]] || {
    rm -rf "$temp"; echo "error: $url does not match $url.sha256" >&2; exit 1; }
  chmod 755 "$temp/$file"
  mv -f "$temp/$file" "$dir/$file"
  rm -rf "$temp"
  printf '%s\n' "$want" > "$dir/$file.sha256"
  echo "fetched same-tree $file $key to $dir/$file"
}

fetch_tree_companions() {
  local companions="${3:-all}"
  # Windows has one companion, the terminal host; the Windows daemon has no
  # app, cloud or browser host.
  if [[ -n "$(exe_suffix)" ]]; then
    [[ "$companions" == all ]] || { echo "error: acpmux-only fetch is only supported on macOS" >&2; exit 2; }
    fetch_tree_windows_host "$1" "$2"
    return 0
  fi
  if [[ "$companions" == acpmux ]]; then
    fetch_tree_companion "$1" "$2" acpmux acpmux
    return 0
  fi
  fetch_tree_companion "$1" "$2" app-host cmux-app-host
  fetch_tree_companion "$1" "$2" cloud-server cmux-cloud-plugin
  fetch_tree_companion "$1" "$2" browser-host cmux-browser-host
  fetch_tree_companion "$1" "$2" host cmux-tui-host
  fetch_tree_companion "$1" "$2" holder cmux-holder
  fetch_tree_companion "$1" "$2" agent-screen-detection cmux-agent-screen-detection
  fetch_tree_companion "$1" "$2" launch-preread cmux-launch-preread
  # The app bundles acpmux too; a tree published before its build carried
  # acpmux has none, and the app build compiles it (build-acpmux.sh).
  fetch_tree_companion "$1" "$2" acpmux acpmux
}

fetch_tree() {
  local key base_key wait_key dir binary url actual temp_dir file
  key="$(checkout_tree_key)"
  file="$(tree_binary_file)"
  if local_build_matches "${CMUX_TUI_CLIENT_LOCAL:-}"; then
    echo "same-tree cmux-tui $key: using the local build of this source, $CMUX_TUI_CLIENT_LOCAL"
    return 0
  fi
  refuse_dirty_source
  dir="$(tree_dir "$key")"
  binary="$dir/$file"
  # The cache dir carries the v2 key's name even when the binary came from the
  # compatibility publication, so fetched-key records the source; a cache without that
  # record is fetched again rather than reported as an unknown source.
  if [[ -f "$binary" && -f "$dir/$file.sha256" && -s "$dir/fetched-key" &&
        "$(sha256_of "$binary")" == "$(cat "$dir/$file.sha256")" ]]; then
    echo "same-tree cmux-tui $key already present: $binary"
    echo "cmux-tui tree $key already present, fetched from $(tree_source_label "$(awk '{print $1}' "$dir/fetched-key")" "$key")"
    fetch_tree_companions "$key" "$dir"
    return 0
  fi
  url="$BASE/tree/$key/$(tree_asset)"
  mkdir -p "$dir"
  temp_dir="$(mktemp -d "$dir/.fetch.XXXXXX")"
  # shellcheck disable=SC2064 # expand now: the trap must remove this temp dir
  trap "rm -rf '$temp_dir'" EXIT
  refuse_unpushed_source
  wait_key="$key"
  if base_key="$(pull_request_base_key 2>/dev/null)"; then
    if [[ "$base_key" == "$key" ]]; then
      echo "pull-request cmux-tui tree $key matches base tree; waiting for the base publication (bounded)" >&2
    else
      echo "pull-request cmux-tui tree $key differs from base tree $base_key; waiting for its own publication (bounded)" >&2
    fi
  fi
  if [[ -n "${CMUX_TUI_TREE_KEY:-}" ]]; then
    echo "cmux-tui tree $key from CMUX_TUI_TREE_KEY: this pull request changes no cmux-tui path, so it runs on the newest published tree in its history" >&2
  fi
  require_target_in_tree "$wait_key" "$(checkout_legacy_tree_key)"
  wait_for_tree "$wait_key" "$temp_dir/sha256" "$(checkout_legacy_tree_key)"
  if [[ "$published_key" != "$key" ]]; then
    echo "same-tree cmux-tui $key: using its compatibility publication $published_key (CMUX-TUI-TREE-KEY-V2)" >&2
    url="$BASE/tree/$published_key/$(tree_asset)"
  fi
  download "$url" "$temp_dir/$file" || { echo "error: could not download $url" >&2; exit 1; }
  actual="$(sha256_of "$temp_dir/$file")"
  [[ "$actual" == "$published" ]] || { echo "error: $url has sha256 $actual, but $url.sha256 publishes $published" >&2; exit 1; }
  download "$BASE/tree/$published_key/source.json" "$temp_dir/source.json" 2>/dev/null || echo '{}' > "$temp_dir/source.json"
  chmod 755 "$temp_dir/$file"
  # Rename into place: a rewritten Mach-O keeps a stale code signature.
  mv -f "$temp_dir/source.json" "$dir/source.json"
  mv -f "$temp_dir/$file" "$binary"
  printf '%s\n' "$published" > "$dir/$file.sha256"
  if [[ "$published_key" == "$key" ]]; then echo "$published_key v2"; else echo "$published_key compatibility"; fi > "$dir/fetched-key"
  echo "fetched same-tree cmux-tui $key to $binary"
  echo "fetched cmux-tui tree $(tree_source_label "$published_key" "$key")"
  fetch_tree_companions "$key" "$dir"
}

# The Windows companion is attested by the Windows completion record, not
# source.json's Unix manifest: Windows can be built by a later commit of the
# same tree. Verify the publication selected by wait_for_tree (including a
# compatibility key) and the already verified daemon digest before using it.
fetch_tree_windows_acpmux() {
  local key="$1" dir="$2" daemon_sha="$3" temp="$4" asset file want url
  asset="cmux-tui-acpmux-$TARGET.exe"
  file=acpmux.exe
  url="$BASE/tree/$key/$asset"
  download "$BASE/tree/$key/completion-windows.json" "$temp/completion-windows.json" || {
    echo "error: tree $key has no Windows completion record; no verified ACPmux" >&2
    exit 1
  }
  want="$(python3 - "$temp/completion-windows.json" "$key" "$(tree_asset)" "$daemon_sha" "$asset" <<'PY_WINDOWS_ACPMUX'
import json
import re
import sys

path, key, daemon, daemon_sha, asset = sys.argv[1:]
try:
    with open(path, encoding="utf-8") as stream:
        completion = json.load(stream)
    if completion.get("schemaVersion") != 1 or completion.get("key") != key:
        raise ValueError("completion does not identify the requested tree")
    if not re.fullmatch(r"[0-9a-f]{40}", completion.get("sourceCommit", "")):
        raise ValueError("completion does not identify a Windows source commit")
    binaries = completion["binaries"]
    if not re.fullmatch(r"[0-9a-f]{64}", daemon_sha) or binaries.get(daemon) != daemon_sha:
        raise ValueError("completion does not attest the selected daemon")
    digest = binaries.get(asset, "")
    if not re.fullmatch(r"[0-9a-f]{64}", digest):
        raise ValueError("completion has no valid ACPmux digest")
    print(digest)
except (OSError, ValueError, KeyError, TypeError, AttributeError) as error:
    sys.exit(f"error: invalid Windows completion: {error}")
PY_WINDOWS_ACPMUX
)" || exit 1
  if [[ ! -f "$dir/$file" || "$(sha256_of "$dir/$file")" != "$want" ]]; then
    download "$url" "$temp/$file" || {
      echo "error: could not download $url" >&2; exit 1; }
    [[ "$(sha256_of "$temp/$file")" == "$want" ]] || {
      echo "error: $url does not match its Windows completion digest" >&2; exit 1; }
    chmod 755 "$temp/$file"
    mv -f "$temp/$file" "$dir/$file"
  fi
  chmod 755 "$dir/$file"
  printf '%s\n' "$want" > "$dir/$file.sha256"
  echo "using attested same-tree acpmux companion: $dir/$file"
}

# Fetch only the attested acpmux companion for the requested host target. The
# app build calls this before build-acpmux.sh and does not need the daemon or
# the app/cloud/browser/plugin companions, which are fetched later by the
# bundle job. Keep the tree publication and source manifest checks from the
# full fetch so a companion can never be accepted from an unverified owner.
fetch_tree_acpmux() {
  local key dir temp_dir owner manifest_sha published_sha source_file
  key="$(checkout_tree_key)"
  TARGET="$(host_tree_target)"
  refuse_dirty_source
  dir="$(tree_dir "$key")"
  mkdir -p "$dir"
  temp_dir="$(mktemp -d "$dir/.acpmux-fetch.XXXXXX")"
  # shellcheck disable=SC2064 # expand now: the trap must remove this temp dir
  trap "rm -rf '$temp_dir'" EXIT
  refuse_unpushed_source
  require_target_in_tree "$key" "$(checkout_legacy_tree_key)"
  wait_for_tree "$key" "$temp_dir/sha256" "$(checkout_legacy_tree_key)"
  published_sha="$published"
  if [[ -n "$(exe_suffix)" ]]; then
    fetch_tree_windows_acpmux "$published_key" "$dir" "$published_sha" "$temp_dir"
    return 0
  fi
  source_file="$dir/source.json"
  download "$BASE/tree/$published_key/source.json" "$temp_dir/source.json" 2>/dev/null || {
    echo "error: could not download $BASE/tree/$published_key/source.json" >&2
    exit 1
  }
  owner="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("commit") or "")' "$temp_dir/source.json" 2>/dev/null || true)"
  [[ "$owner" =~ ^[0-9a-f]{40}$ ]] || {
    echo "error: tree $key has no valid source commit in its attested source.json" >&2
    exit 1
  }
  download "$BASE/$owner/manifest.json" "$temp_dir/manifest.json" 2>/dev/null || {
    echo "error: could not download $BASE/$owner/manifest.json" >&2
    exit 1
  }
  manifest_sha="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["binaries"].get(sys.argv[2]) or "")' "$temp_dir/manifest.json" "cmux-tui-$TARGET" 2>/dev/null || true)"
  [[ "$manifest_sha" == "$published_sha" ]] || {
    echo "error: $BASE/$owner/manifest.json does not attest cmux-tui-$TARGET for tree $key" >&2
    exit 1
  }
  mv -f "$temp_dir/source.json" "$source_file"
  # The manifest above already attests this tree. Use that same snapshot
  # for the companion digest, avoiding another network request.
  fetch_tree_companion "$key" "$dir" acpmux acpmux "$temp_dir/manifest.json" "$owner"
  [[ -x "$dir/acpmux" && -f "$dir/acpmux.sha256" && "$(cat "$dir/acpmux.sha256")" != none ]] || {
    echo "error: tree $key has no verified acpmux companion" >&2
    exit 1
  }
  echo "using attested same-tree acpmux companion: $dir/acpmux"
  # The arm64 companion above is thin. A universal build (a Release reload:
  # CMUX_NEXT_ACPMUX_ARCHS="arm64 x86_64") also needs the owner's x86_64 slice,
  # attested by the same manifest; build-acpmux.sh joins the two. Only main and
  # rc/** publish it, so elsewhere it is recorded as none and build-acpmux.sh
  # names the missing architecture instead of a failed fetch (a developer Mac's
  # RAM bench at 7802ece0, 2026-11-22: the fetch succeeded, reload.sh then said
  # "no published acpmux of its cmux-tui tree could be fetched").
  if [[ "$TARGET" == "$GATE_TARGET" ]] && acpmux_wants_x86_64; then
    local x86_dir
    TARGET=x86_64-apple-darwin
    x86_dir="$(tree_dir "$key")"
    mkdir -p "$x86_dir"
    cp -f "$source_file" "$x86_dir/source.json"
    fetch_tree_companion "$key" "$x86_dir" acpmux acpmux "$temp_dir/manifest.json" "$owner"
    TARGET="$GATE_TARGET"
    if [[ -x "$x86_dir/acpmux" && "$(cat "$x86_dir/acpmux.sha256")" != none ]]; then
      echo "using attested same-tree x86_64 acpmux companion: $x86_dir/acpmux"
    else
      echo "note: tree $key has no x86_64 acpmux (published on main and rc/** only)"
    fi
  fi
}

# Whether the acpmux build asks for an x86_64 slice (build-acpmux.sh reads the same variables).
acpmux_wants_x86_64() { [[ "${CMUX_NEXT_ACPMUX_ARCHS:-${ARCHS:-}}" =~ x86_64|amd64 ]]; }

# The cmux-next gate: waits for this checkout's tree like fetch, without
# downloading the binary. A commit superseded by a newer branch head (its
# artifacts runs were cancelled or skipped) is not a failure: it prints a
# notice and writes superseded=true to GITHUB_OUTPUT, and the jobs that need
# the binary are skipped. A failed publish, or a timeout, exits 1.
wait_for_checkout_tree() {
  local key temp_dir
  key="$(tree_key HEAD)"
  refuse_dirty_source
  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/cmux-tui-tree.XXXXXX")"
  # shellcheck disable=SC2064 # expand now: the trap must remove this temp dir
  trap "rm -rf '$temp_dir'" EXIT
  tree_superseded_by=""
  CMUX_TUI_TREE_ALLOW_SUPERSEDED=1 wait_for_tree "$key" "$temp_dir/sha256" "$(legacy_tree_key HEAD)"
  if [[ -n "$tree_superseded_by" ]]; then
    echo "::notice title=cmux-tui tree superseded::$(git rev-parse HEAD) was superseded by $tree_superseded_by on ${GITHUB_REF#refs/heads/}: its cmux-tui tree $key was not published, so the jobs that need it are skipped (the newer head is tested)."
    echo "cmux-tui tree $key: superseded by $tree_superseded_by"
    [[ -n "${GITHUB_OUTPUT:-}" ]] && echo "superseded=true" >> "$GITHUB_OUTPUT"
    return 0
  fi
  echo "cmux-tui tree $key is published: $(tree_source_label "$published_key" "$key")"
  [[ -n "${GITHUB_OUTPUT:-}" ]] && echo "superseded=false" >> "$GITHUB_OUTPUT"
  return 0
}

# Prints whether tree <key> (v2) or <legacy> (historical keys of the same commit) is
# published now: one request each, no wait.
tree_published() {
  local key="$1" legacy="${2:-}" url candidate
  for candidate in "$key" $legacy; do
    [[ "$candidate" =~ ^[0-9a-f]{40}$ ]] || return 1
    url="$BASE/tree/$candidate/$(tree_asset).sha256"
    # The query string bypasses a cached 404 at the CDN edge.
    if curl -fsSL --proto '=https' --connect-timeout 20 --max-time 60 "$url?t=$(date +%s)" 2>/dev/null \
        | awk 'NR==1 && $1 ~ /^[0-9a-f]{64}$/ { found=1 } END { exit !found }'; then
      return 0
    fi
  done
  return 1
}

# The cmux-next same-tree check (path routing): looks for this checkout's tree
# once and never waits. Writes to GITHUB_OUTPUT (and prints) tree_key and
#   tree_state=ready       published: the tree jobs run in this run
#   tree_state=deferred    an artifacts run that can publish it is active; when
#                          it ends, scripts/ci/cmux_next_tree_notify.py starts
#                          the tree jobs (cmux-next same-tree mode)
#   tree_state=superseded  a push whose artifacts runs were cancelled or skipped
#                          while the branch moved on: nothing to test (with
#                          CMUX_TUI_TREE_TIP_SUITE set, a tip suite, deferred
#                          instead: no newer run tests this exact commit)
#   tree_state=failed      nothing will publish it (tree_reason says why)
#   tree_state=skipped     CMUX_TUI_TREE_BASE_FALLBACK=1 and no tree in the
#                          history is published: the tree jobs do not run
# plus tree_refill=1 and tree_source=<publisher sha> when a deferred or failed
# tree may have no live run to fill it (the publisher's runs were unread for the
# rate limit, or ended without publishing): cmux-next's same-tree-refill job
# (scripts/ci/cmux_next_tree_refill.py) then makes sure one does.
# With CMUX_TUI_TREE_BASE_FALLBACK=1 a tree that is not ready is replaced by
# the newest published one in the history (resolve-newest-published): ready,
# with tree_fetch_key= for the tree jobs' CMUX_TUI_TREE_KEY.
# The publisher is CMUX_TUI_TREE_PUBLISHER_SHA's artifacts runs (push and
# dispatch). A pull request whose merge keeps the base's tree waits for the base
# push's runs. One with its own merge tree has no publisher (GitHub runs
# pull_request_target only from the default branch). Without
# CMUX_TUI_TREE_DISPATCH (cmux-next path routing, which is read-only) the probe
# waits up to CMUX_TUI_TREE_PUBLISHER_WAIT_SECONDS for a trusted publication.
# A scheduled DEV run (workflow_dispatch with no
# publisher SHA) looks once, read-only, for its push's run or a same-tree run
# and defers to it the same way. With
# CMUX_TUI_TREE_DISPATCH=1 (same-repository PRs) only waits for a trusted
# publisher; it never creates a helper ref or dispatches a credentialed run.
# A missing or
# unreadable run list is re-checked once
# after CMUX_TUI_TREE_RECHECK_SECONDS (default 20): a push's runs can appear a
# moment after the push. A GitHub API rate limit is waited out within
# CMUX_TUI_TREE_RATE_LIMIT_WAIT_SECONDS (github_get); one that resets later
# defers (the publisher's end starts or fails the tree jobs), never fails.
# Exit 0 for every state.
probe_checkout_tree() {
  local key legacy publisher="${CMUX_TUI_TREE_PUBLISHER_SHA:-}"
  local base_key="" source="" state="" reason="" recheck="${CMUX_TUI_TREE_RECHECK_SECONDS:-20}" superseded=""
  local fetch_key="" resolved="" publisher_unknown="" head_sha="" refill=""
  key="$(tree_key HEAD)"
  legacy="$(legacy_tree_key HEAD)"
  [[ "$legacy" == "$key" ]] && legacy=""
  [[ "$recheck" =~ ^[0-9]+$ ]] || { echo "error: CMUX_TUI_TREE_RECHECK_SECONDS must be whole seconds" >&2; exit 2; }
  refuse_dirty_source
  # A pull request's synthetic merge tree is not published by an untrusted
  # pin branch; trusted feat-cmux-next publication is the safe path.
  pin_push_hint() {
    local sha
    sha="$(git -C "$repo_root" rev-parse HEAD)"
    printf 'This tree has no artifact yet; re-run after feat-cmux-next publishes it (or use a local build with CMUX_NEXT_TUI_BIN=<path>)'
  }
  probe_state() {
    if tree_published "$key" "$legacy"; then echo ready; return; fi
    case "$source" in
      commit:*) artifacts_runs_state_or_limited "${source#commit:}" ;;
      *) echo none ;;
    esac
  }
  if [[ -n "$publisher" ]]; then
    if [[ ! "$publisher" =~ ^[0-9a-f]{40}$ ]]; then
      reason="CMUX_TUI_TREE_PUBLISHER_SHA is not a 40-hex commit"
    elif [[ "$(tree_key "$publisher" 2>/dev/null)" != "$key" ]]; then
      reason="the publisher commit $publisher does not have tree $key"
    else
      source="commit:$publisher"
    fi
  elif base_key="$(pull_request_base_key 2>/dev/null)" && [[ "$base_key" == "$key" ]]; then
    source="commit:$(git -C "$repo_root" rev-parse HEAD^1)"
  elif [[ "${GITHUB_EVENT_NAME:-}" == pull_request ]] && head_sha="$(git -C "$repo_root" rev-parse --verify -q HEAD^2)" \
      && [[ "$(tree_key "$head_sha" 2>/dev/null)" == "$key" ]] \
      && [[ "$(artifacts_runs_state_or_limited "$head_sha")" != none ]]; then
    # A same-repository pull request whose merge keeps its head's tree: the
    # head's push publishes it. Read from git, so no API listing (which can
    # fail under the fetch budget or the rate limit) decides the publisher.
    # Only when that push has an artifacts run: a definite `none` (a publish
    # that main starts instead) falls through to the same-key search below,
    # as before #43406 (pin-cmux-tui-probe.test.sh case (d)).
    source="commit:$head_sha"
  elif [[ ("${GITHUB_EVENT_NAME:-}" == pull_request || "${GITHUB_EVENT_NAME:-}" == workflow_dispatch \
      || "${CMUX_TUI_TREE_DISPATCH:-}" == 1) ]] \
      && ! tree_published "$key" "$legacy"; then
    tree_publisher_sha=""
    if [[ "${CMUX_TUI_TREE_DISPATCH:-}" == 1 ]]; then
      ensure_tree_publisher "$key" "$(git -C "$repo_root" rev-parse HEAD)" "${CMUX_TUI_TREE_HEAD_SHA:-}"
    else
      # Read-only path routing starts nothing and waits for a trusted
      # publication. A scheduled DEV run (workflow_dispatch, no publisher SHA) defers the
      # same way to its push's artifacts run, or to the same-key run that push
      # run handed the build to (one look; dev-daily-tree-wait then waits).
      await_outside_publisher "$key" "$(git -C "$repo_root" rev-parse HEAD)"
    fi
    [[ -n "$tree_publisher_sha" ]] && source="commit:$tree_publisher_sha"
    [[ -z "$tree_publisher_sha" && "${tree_publisher_action:-}" == unknown ]] && publisher_unknown=1
  fi
  if [[ -n "$source" && -z "${GH_TOKEN:-}" ]]; then
    reason="no GH_TOKEN to read the cmux-tui artifacts runs"; source=""
  fi
  state="$(probe_state)"
  if [[ "$state" == none || "$state" == unknown ]] && [[ -n "$source" ]] && (( recheck > 0 )); then
    echo "cmux-tui artifacts runs for ${source#*:}: $state; checking once more in ${recheck}s" >&2
    sleep "$recheck"
    state="$(probe_state)"
  fi
  case "$state" in
    ready) reason="published" ;;
    active) state=deferred
      reason="an active cmux-tui artifacts run (${source#*:}) publishes tree $key; its publish starts the tree jobs" ;;
    ended\ *)
      superseded=""
      [[ "$source" == commit:* && -n "$publisher" ]] && superseded="$(superseded_by "$publisher" "$state")"
      if [[ -n "$superseded" && -n "${CMUX_TUI_TREE_TIP_SUITE:-}" ]]; then
        # A tip suite (cmux-next.yml tip_daemon_suite) is the base's verdict for this exact commit, and in a
        # landing burst the push that would publish its tree is always cancelled by the next one: until
        # 2026-11-27 every such run read superseded and skipped daemon-test (one daemon-test verdict in 14
        # tip daemon suite runs from 21:54Z to 05:23Z). No other run tests this commit's daemon tree, so
        # the newer head being tested does not apply. Its wait marker (tip_suite, which
        # cmux_next_tree_notify.is_current keeps past a moved tip) waits for the tree's next publish: the
        # next window's push with this key, or cmux-tui-tree-request.yml.
        state=deferred
        reason="the cmux-tui artifacts run for ${source#*:} was cancelled by a newer push ($superseded), and this tip suite tests this exact commit; tree $key's next publish starts the tree jobs"
      elif [[ -n "$superseded" ]]; then
        state=superseded
        reason="$(git -C "$repo_root" rev-parse HEAD) was superseded by $superseded on ${GITHUB_REF#refs/heads/}: its tree $key was not published, and the newer head is tested"
      elif [[ "$source" == commit:* && -n "$publisher" ]] && artifacts_runs_coalesced "$publisher"; then
        # A coalesced push (cmux-tui-artifacts.yml's coalesce job: one feat-cmux-next build per
        # window, #48943) builds nothing by design, so its success is no failed publish. Until
        # 2026-11-22 the tip read it as one, and every coalesced tip's same-tree cmux-tui was red
        # (run 44988509777 at 80e3d5099479: "ended without publishing tree 3c101a06 (success)").
        # The wait marker stays: the tree's next publish (the next window's push with this key, a
        # re-run of this run, or cmux-tui-tree-request.yml) starts the tree jobs.
        state=deferred
        reason="the cmux-tui artifacts run for ${source#*:} was coalesced (one feat-cmux-next build per window, base-coalesce.yml), so it builds no tree; tree $key's next publish starts the tree jobs"
      else
        reason="the cmux-tui artifacts runs for ${source#*:} ended without publishing tree $key (${state#ended }). Re-run that run, or for an unmerged commit: $(pin_push_hint)"
        state=failed
        # DEFERRED_TREE_HAS_A_FILLER (cmux#51086): no live run will publish the tree; the run's
        # same-tree-refill job re-runs that publisher once, or reports the tier red (tree_refill).
        refill=1
      fi ;;
    none)
      if [[ -z "$source" && -n "$publisher_unknown" && "${GITHUB_EVENT_NAME:-}" == pull_request ]]; then
        # SAME_TREE_STATUS_NEVER_SILENT: this merge tree is neither the base's nor
        # the head's (both checked above, from git), and no run builds a pull
        # request's merge. A deferral here leaves a wait marker no publish
        # ends, and the PR's required same-tree status never posts
        # (2026-11-14: cmux#43400 tree a9c19390, cmux#43027 tree afcdb2bb).
        # Red and retryable instead.
        state=failed
        reason="tree $key is this pull request's own merge of a base whose cmux-tui source moved: neither the base's nor the head's push publishes it, and the active cmux-tui artifacts runs could not all be compared with it in time. Update the branch (gh pr update-branch) so its merge tree is the tree its push publishes"
      elif [[ -z "$source" && -n "$publisher_unknown" ]]; then
        # Fails open: the active runs could not all be compared in time, so a
        # same-tree publisher may exist. Deferred leaves the wait marker (and a
        # DEV run's dev-daily-tree-wait polls) instead of reporting a red.
        state=deferred
        reason="the active cmux-tui artifacts runs could not all be compared with tree $key in time (fetch budget or GitHub API), so one may be publishing it; its publish starts the tree jobs"
      elif [[ -z "$source" ]]; then
        reason="${reason:-no cmux-tui artifacts run can publish tree $key}. $(pin_push_hint)"
        state=failed
      else
        reason="no cmux-tui artifacts run exists for ${source#*:}, so nothing publishes tree $key. $(pin_push_hint)"
        state=failed
      fi ;;
    rate-limited)
      # Fails open, never red: the API refused the read for its rate limit and
      # resets after this check's wait (github_get above). The publisher's
      # artifacts run, when it ends, starts the tree jobs through the wait
      # marker (published) or reports the miss (cmux_next_tree_notify.py).
      state=deferred
      # DEFERRED_TREE_HAS_A_FILLER (cmux#51086): an unread publisher may already have ended unpublished
      # (cmux#50471 at 0d0b49cc: run 45060021944 hung in a download, its notify was refused, and every re-run
      # of the pull request's run deferred to it again). tree_refill=1 has the run's same-tree-refill job wait
      # out the limit and read it: published, live, re-run once, or reported red. Never a wait on nothing.
      refill=1
      reason="the GitHub API rate limit refused reading the cmux-tui artifacts runs for ${source#*:} and resets after this check's wait, so this run does not wait for tree $key: its publisher's artifacts run starts the tree jobs when it publishes, or reports the miss when it ends without publishing; same-tree-refill reads it once the limit resets" ;;
    *) state=failed
      reason="could not read the cmux-tui artifacts runs for ${source#*:} (GitHub API), so no publisher of tree $key is known; re-run this check" ;;
  esac
  # A pull request that changes no cmux-tui or ghostty-next path
  # (CMUX_TUI_TREE_BASE_FALLBACK=1 from path routing) is not held to its merge
  # tree: when that is not ready, its tree jobs run on the newest published
  # tree in its history, or are skipped when there is none. Never failed.
  if [[ "$state" != ready && "${CMUX_TUI_TREE_BASE_FALLBACK:-}" == 1 ]]; then
    if resolved="$(CMUX_TUI_TREE_DISPATCH='' GITHUB_STEP_SUMMARY='' resolve_newest_published_tree)"; then
      fetch_key="$(awk -F= '$1 == "key" { print $2 }' < <(printf '%s\n' "$resolved"))"
      reason="this pull request changes no cmux-tui or ghostty-next path; its tree $key is $state, so the tree jobs use the newest published tree $fetch_key (from $(awk -F= '$1 == "source_commit" { print substr($2, 1, 12) }' < <(printf '%s\n' "$resolved")))"
      state=ready
    else
      reason="this pull request changes no cmux-tui or ghostty-next path, its tree $key is $state, and no tree in its recent history is published; the tree jobs are skipped"
      state=skipped
    fi
  fi
  if [[ "$state" != ready ]]; then
    report_tree_miss "$key"
    case "${tree_publisher_action:-none}:$state" in
      dispatched:*) echo "next: dispatching one cmux-tui-artifacts run for ${tree_publisher_sha:0:12} (CMUX_TUI_TREE_DISPATCH=1); its publish starts the tree jobs" >&2 ;;
      unknown:deferred) echo "next: tree_state=deferred; ${reason}" >&2 ;;
      *:deferred) echo "next: an artifacts run for this tree is active; its publish starts the tree jobs" >&2 ;;
      *) echo "next: tree_state=$state; ${reason}" >&2 ;;
    esac
  fi
  echo "cmux-tui tree $key: $state ($reason)"
  if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    {
      echo "tree_key=$key"
      [[ -z "$fetch_key" ]] || echo "tree_fetch_key=$fetch_key"
      echo "tree_state=$state"
      echo "tree_reason=$(tr -d '\r\n' < <(printf '%s\n' "$reason"))"
      if [[ -n "$refill" && "$state" != ready && "$state" != skipped && "$source" == commit:* ]]; then
        echo "tree_refill=1"
        echo "tree_source=${source#commit:}"
      fi
    } >> "$GITHUB_OUTPUT"
  fi
  return 0
}

# Prints the commit whose attested commit-addressed artifacts carry this
# checkout's tree binary (nightly installs that commit's universal client).
resolve_tree_commit() {
  local key temp_dir commit manifest_sha
  key="$(tree_key HEAD)"
  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/cmux-tui-tree.XXXXXX")"
  # shellcheck disable=SC2064 # expand now: the trap must remove this temp dir
  trap "rm -rf '$temp_dir'" EXIT
  wait_for_tree "$key" "$temp_dir/sha256" "$(legacy_tree_key HEAD)"
  download "$BASE/tree/$published_key/source.json" "$temp_dir/source.json" || {
    echo "error: $BASE/tree/$published_key/source.json is missing" >&2; exit 1; }
  commit="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("commit") or "")' "$temp_dir/source.json")"
  [[ "$commit" =~ ^[0-9a-f]{40}$ ]] || { echo "error: tree $key names no source commit" >&2; exit 1; }
  download "$BASE/$commit/manifest.json" "$temp_dir/manifest.json" || {
    echo "error: $BASE/$commit/manifest.json is missing" >&2; exit 1; }
  manifest_sha="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["binaries"].get(sys.argv[2], ""))' "$temp_dir/manifest.json" "cmux-tui-$TARGET")"
  [[ "$manifest_sha" == "$published" ]] || {
    echo "error: commit $commit published cmux-tui-$TARGET $manifest_sha, not tree $key's $published" >&2; exit 1; }
  if [[ "${CMUX_TUI_TREE_REQUIRE_X86_64:-}" == 1 ]] && ! manifest_has_universal_darwin "$temp_dir/manifest.json"; then
    local pub_sha wait_seconds poll check_every deadline next_check state misses=0
    pub_sha="${CMUX_TUI_TREE_PUBLISHER_SHA:-$(git -C "$repo_root" rev-parse HEAD)}"
    wait_seconds="${CMUX_TUI_TREE_WAIT_SECONDS:-2700}"
    poll="${CMUX_TUI_TREE_POLL_SECONDS:-20}"
    check_every="${CMUX_TUI_TREE_RUN_CHECK_SECONDS:-300}"
    [[ "$wait_seconds" =~ ^[0-9]+$ ]] || { echo "error: CMUX_TUI_TREE_WAIT_SECONDS must be whole seconds" >&2; exit 2; }
    [[ "$poll" =~ ^[1-9][0-9]*$ ]] || { echo "error: CMUX_TUI_TREE_POLL_SECONDS must be positive whole seconds" >&2; exit 2; }

    resolve_exact_universal_ready() {
      if [[ "$pub_sha" =~ ^[0-9a-f]{40}$ ]] && verify_commit_manifest_universal "$pub_sha" "$temp_dir"; then
        commit="$pub_sha"
        return 0
      fi
      if verify_published_key "$published_key" "$temp_dir" && [[ "$verified_commit" =~ ^[0-9a-f]{40}$ ]]; then
        commit="$verified_commit"
        return 0
      fi
      return 1
    }

    if ! resolve_exact_universal_ready; then
      if (( wait_seconds == 0 )); then
        echo "error: tree $published_key (commit $commit) has no universal (arm64 + x86_64) cmux-tui manifest and CMUX_TUI_TREE_WAIT_SECONDS=0" >&2
        exit 1
      fi
      state="$(universal_artifacts_wait_state "$pub_sha")"
      if [[ "$state" != active && "$state" != unknown && -z "$(active_publisher_for_key "$published_key")" ]]; then
        echo "error: tree $published_key (commit $commit) has no universal (arm64 + x86_64) cmux-tui manifest and no cmux-tui artifacts run is publishing it ($state)" >&2
        exit 1
      fi
      echo "waiting up to ${wait_seconds}s for universal (arm64 + x86_64) cmux-tui manifest of tree $published_key (commit ${pub_sha:0:12}, artifacts runs: $state)" >&2
      deadline=$((SECONDS + wait_seconds))
      next_check=$((SECONDS + check_every))
      while ! resolve_exact_universal_ready; do
        if (( SECONDS >= deadline )); then
          echo "error: timed out after ${wait_seconds}s waiting for universal (arm64 + x86_64) cmux-tui manifest of tree $published_key" >&2
          exit 1
        fi
        if (( SECONDS >= next_check )); then
          state="$(universal_artifacts_wait_state "$pub_sha")"
          if [[ "$state" != active && "$state" != unknown && -z "$(active_publisher_for_key "$published_key")" ]]; then
            misses=$((misses + 1))
            if (( misses >= 2 )); then
              echo "error: cmux-tui artifacts run for tree $published_key ended without publishing a universal (arm64 + x86_64) manifest ($state)" >&2
              exit 1
            fi
          else
            misses=0
          fi
          next_check=$((SECONDS + check_every))
        fi
        sleep "$poll"
      done
    fi
  fi
  echo "resolved cmux-tui tree $(tree_source_label "$published_key" "$key")" >&2
  echo "$commit"
}

# Release and RC builds: the daemon of HEAD's own tree, waiting for its
# publication (bounded by CMUX_TUI_TREE_WAIT_SECONDS) like resolve-commit, in
# resolve-newest-published's output shape with source_commit=HEAD and behind=0.
# The publishing commit may be an older commit with the same tree key; its
# attested manifest carries the same cmux-tui sha256 (resolve_tree_commit checks).
resolve_exact_tree() {
  local out commit head tip_key
  head="$(git -C "$repo_root" rev-parse HEAD)"
  tip_key="$(tree_key HEAD)"
  out="$(mktemp "${TMPDIR:-/tmp}/cmux-tui-exact.XXXXXX")"
  # Same shell, not $(...): resolve_tree_commit sets published_key.
  resolve_tree_commit > "$out"
  commit="$(cat "$out")"
  rm -f "$out"
  [[ "$commit" =~ ^[0-9a-f]{40}$ ]] || { echo "error: resolve-commit printed no commit for ${head:0:12}" >&2; exit 1; }
  echo "resolved cmux-tui tree $published_key for ${head:0:12} itself; published by $commit" >&2
  printf 'commit=%s\nkey=%s\nsource_commit=%s\ntip_key=%s\nbehind=0\nbehind_hours=0\n' \
    "$commit" "$published_key" "$head" "$tip_key"
  if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    {
      echo "### cmux-tui client"
      echo "- tree: \`$published_key\` (this commit's own tree)"
      echo "- build commit (app and daemon): \`$head\`"
      echo "- publishing commit (manifest sha256 verified): \`$commit\`"
    } >> "$GITHUB_STEP_SUMMARY"
  fi
}

# verify_published_key <key> <temp dir>: whether tree <key> is published for
# $TARGET and verified: its sha256, the commit its source.json names, and that
# commit's attested manifest carrying the same sha256. Sets verified_commit,
# verified_sha and verified_manifest_sha. Returns 0 verified, 1 not published
# (no sha256; a failed read counts as not published), 2 published but
# unverifiable. resolve-newest-published and verify-key (the tree-commit
# marker writer, scripts/cmux-next/tree-commit-marker.sh) share it.
manifest_has_universal_darwin() {
  python3 -c '
import json, re, sys
bins = json.load(open(sys.argv[1])).get("binaries") or {}
for name in ("cmux-tui-aarch64-apple-darwin", "cmux-tui-x86_64-apple-darwin"):
    v = bins.get(name, "")
    if not isinstance(v, str) or not re.fullmatch(r"[0-9a-f]{64}", v):
        raise SystemExit(1)
' "$1" 2>/dev/null
}

verify_commit_manifest_universal() {
  local rev="$1" dir="$2" had_manifest=0
  if download "$BASE/$rev/manifest.json?t=$(date +%s)" "$dir/commit-manifest.json" 2>/dev/null; then
    had_manifest=1
    if manifest_has_universal_darwin "$dir/commit-manifest.json"; then
      return 0
    fi
  fi
  if download "$BASE/$rev/manifest-universal.json?t=$(date +%s)" "$dir/commit-manifest-universal.json" 2>/dev/null \
    && manifest_has_universal_darwin "$dir/commit-manifest-universal.json"; then
    return 0
  fi
  (( had_manifest )) && return 2
  return 1
}

verify_published_key() {
  local key="$1" dir="$2"
  verified_commit="" verified_sha="" verified_manifest_sha=""
  # The query string bypasses a cached 404 at the CDN edge: the nightly's
  # second search follows a wait that saw this tree publish.
  download "$BASE/tree/$key/cmux-tui-$TARGET.sha256?t=$(date +%s)" "$dir/sha256" 2>/dev/null || return 1
  verified_sha="$(awk 'NR==1{print $1}' "$dir/sha256")"
  if [[ "$verified_sha" =~ ^[0-9a-f]{64}$ ]] \
    && download "$BASE/tree/$key/source.json" "$dir/source.json" 2>/dev/null; then
    verified_commit="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("commit") or "")' "$dir/source.json" 2>/dev/null || true)"
  fi
  if [[ "$verified_commit" =~ ^[0-9a-f]{40}$ ]] && download "$BASE/$verified_commit/manifest.json" "$dir/manifest.json" 2>/dev/null; then
    verified_manifest_sha="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["binaries"].get(sys.argv[2], ""))' "$dir/manifest.json" "cmux-tui-$TARGET" 2>/dev/null || true)"
  fi
  [[ -n "$verified_manifest_sha" && "$verified_manifest_sha" == "$verified_sha" ]] || return 2
  if [[ "${CMUX_TUI_TREE_REQUIRE_X86_64:-}" == 1 ]]; then
    if manifest_has_universal_darwin "$dir/manifest.json"; then
      return 0
    fi
    if download "$BASE/$verified_commit/manifest-universal.json?t=$(date +%s)" "$dir/manifest-universal.json" 2>/dev/null \
      && manifest_has_universal_darwin "$dir/manifest-universal.json"; then
      return 0
    fi
    # Check tree-level universal marker written by an earlier RC run on the same cmux-tui tree.
    local u_commit="" u_manifest="" u_arm_sha="" u_actual_sha=""
    if download "$BASE/tree/$key/universal.json?t=$(date +%s)" "$dir/universal.json" 2>/dev/null; then
      read -r u_commit u_manifest u_arm_sha < <(python3 -c '
import json, re, sys
d = json.load(open(sys.argv[1]))
k, c, m = d.get("key"), d.get("commit"), d.get("manifest")
arm = (d.get("binaries") or {}).get("cmux-tui-" + sys.argv[3], "")
if k == sys.argv[2] and isinstance(c, str) and re.fullmatch(r"[0-9a-f]{40}", c) and m in ("manifest.json", "manifest-universal.json") and isinstance(arm, str) and re.fullmatch(r"[0-9a-f]{64}", arm):
    print(c, m, arm)
' "$dir/universal.json" "$key" "$TARGET" 2>/dev/null || true)
      if [[ "$u_commit" =~ ^[0-9a-f]{40}$ ]] \
        && download "$BASE/$u_commit/$u_manifest?t=$(date +%s)" "$dir/u-manifest.json" 2>/dev/null \
        && manifest_has_universal_darwin "$dir/u-manifest.json"; then
        u_actual_sha="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["binaries"].get(sys.argv[2], ""))' "$dir/u-manifest.json" "cmux-tui-$TARGET" 2>/dev/null || true)"
        if [[ -n "$u_actual_sha" && "$u_actual_sha" == "$u_arm_sha" ]]; then
          verified_commit="$u_commit"
          return 0
        fi
      fi
    fi
    return 3
  fi
}

# Prints commit=<publishing commit> for a verified published tree <key>
# (verify_published_key). Exit 1 only when the CDN answers 404 for its sha256
# (not published); 3 for anything else that is not a verified tree: a read
# that is neither 200 nor 404 (a read failure, never "not published") or a
# published tree whose manifest does not carry its sha256.
verify_key_command() {
  local key="${1:-}" dir rc=0
  [[ "$key" =~ ^[0-9a-f]{40}$ ]] || { echo "error: verify-key takes a 40-hex tree key" >&2; exit 2; }
  dir="$(mktemp -d "${TMPDIR:-/tmp}/cmux-tui-verify.XXXXXX")"
  verify_published_key "$key" "$dir" || rc=$?
  rm -rf "$dir"
  case "$rc" in
    0) echo "commit=$verified_commit" ;;
    1)
      # A 404 from a complete transfer only; a failed curl is a read failure.
      local code
      code="$(curl -sS --proto '=https' --connect-timeout 20 --max-time 60 -o /dev/null -w '%{http_code}' \
        "$BASE/tree/$key/cmux-tui-$TARGET.sha256?t=$(date +%s)" 2>/dev/null)" || code=000
      if [[ "$code" == 404 ]]; then echo "tree $key: not published" >&2; exit 1; fi
      echo "error: tree $key: could not read $BASE/tree/$key/cmux-tui-$TARGET.sha256 (HTTP ${code:-000}); a read failure, not \"not published\"" >&2
      exit 3 ;;
    *) echo "tree $key: published, but the manifest of ${verified_commit:-its commit} does not carry its sha256" >&2; exit 3 ;;
  esac
}

# The tree inputs (cmux-tui-tree-inputs.txt) that no published binary compiles in: cmux-tui crates read them
# only in their tests, which the artifacts workflow runs before it publishes, so they are key inputs, but a change
# to them alone leaves every binary of the tree as it was. Each is read at test time and named so in its crate:
# the Settings window's string table (cmux-config language_tests.rs: "so it is read at test time"), the sidebar
# layout cases (cmux-layout-reducer sidebar_layout_tests.rs, tests/sidebar_layout_app.rs) and the v2 gate lines
# (acpmux benches/v2/tests.rs). pin-cmux-tui-same-daemon-key.test.sh fails when one leaves the inputs list.
TEST_ONLY_TREE_INPUTS=(
  "tree Packages/macOS/CmuxNext/Sources/CmuxNextSettingsWindow/Localizable.xcstrings.d"
  "blob Packages/macOS/CmuxNext/Tests/CmuxNextSidebarTests/Fixtures/sidebar-layout-cases.json"
  "tree scripts/cmux-next/v2-gates.d"
)

# same-daemon-key: what a warm slot's DEV build (scripts/cmux-next/loop.py) bundles when HEAD's own tree is
# not published. A lane that adds a Settings string changes Localizable.xcstrings.d, a test-time key input, so
# its tree has a key of its own, published only once it merges: lane/wallpaper-finder-picker (Swift, webviews and
# three Settings strings, no Rust) failed at once in its slot ("cmux-tui for this checkout's tree 5e448ed0... is
# not published ... CMUX_TUI_TREE_WAIT_SECONDS=0 does not wait for it", 2026-12-10). Its base's tree 57af9b43 has
# the same binaries. The newest published tree in HEAD's history (resolve-newest-published, within
# CMUX_TUI_TREE_SEARCH_COMMITS (200) commits and CMUX_TUI_TREE_MAX_AGE_HOURS (168)) is printed when its commit
# has HEAD's copy of every input but TEST_ONLY_TREE_INPUTS; an older tree cannot match when that one does not
# (an input changed after it, and so after every older one). Exit 3 when HEAD's own tree is published, 1 when no
# tree matches (the slot builds the daemons with cargo), 4 when publication could not be read.
same_daemon_key() {
  local own rc=0 out key from
  own="$(tree_key HEAD)" || { echo "same-daemon-key: no tree key for HEAD" >&2; exit 4; }
  (verify_key_command "$own") >/dev/null 2>&1 || rc=$?
  case "$rc" in
    0) echo "same-daemon-key: HEAD's own tree $own is published" >&2; exit 3 ;;
    1) ;;
    *) echo "same-daemon-key: could not tell whether HEAD's tree $own is published (verify-key exit $rc)" >&2; exit 4 ;;
  esac
  out="$(CMUX_TUI_TREE_DISPATCH='' GITHUB_STEP_SUMMARY='' CMUX_TUI_TREE_SAME_PATHS='' \
    CMUX_TUI_TREE_SEARCH_COMMITS="${CMUX_TUI_TREE_SEARCH_COMMITS:-200}" \
    CMUX_TUI_TREE_MAX_AGE_HOURS="${CMUX_TUI_TREE_MAX_AGE_HOURS:-168}" resolve_newest_published_tree)" || {
    echo "same-daemon-key: HEAD's tree $own is not published, and no tree in its history is" >&2
    exit 1
  }
  key="$(awk -F= '$1 == "key" { print $2 }' < <(printf '%s\n' "$out"))"
  from="$(awk -F= '$1 == "source_commit" { print $2 }' < <(printf '%s\n' "$out"))"
  [[ "$key" =~ ^[0-9a-f]{40}$ && "$from" =~ ^[0-9a-f]{40}$ ]] || { echo "same-daemon-key: the resolver printed no key" >&2; exit 4; }
  # The key over HEAD's inputs list less TEST_ONLY_TREE_INPUTS, for both commits: the tree key's own hashing (a
  # `tree` input with listed blobs under it hashes those blobs), so this is the key the test-time inputs leave.
  local compiled_head compiled_from
  compiled_head="$(compiled_inputs_key HEAD)" && compiled_from="$(compiled_inputs_key "$from")" || {
    echo "same-daemon-key: could not key the compiled inputs of HEAD and ${from:0:12}" >&2; exit 4; }
  if [[ "$compiled_head" != "$compiled_from" ]]; then
    echo "same-daemon-key: HEAD's tree $own is not published, and HEAD changes a compiled tree input since ${from:0:12}, whose tree $key is the newest published" >&2
    exit 1
  fi
  echo "same-daemon-key: HEAD's tree $own is not published; tree $key of ${from:0:12} has HEAD's compiled inputs (only test-time inputs differ)" >&2
  echo "$key"
}

# compiled_inputs_key <rev>: cmux_tui_tree_key.py's v2 key of <rev> over this checkout's inputs list without
# TEST_ONLY_TREE_INPUTS.
compiled_inputs_key() {
  python3 -I - "$repo_root/scripts/ci/cmux_tui_tree_key.py" "$script_dir/cmux-tui-tree-inputs.txt" "$1" \
    "${TEST_ONLY_TREE_INPUTS[@]}" <<'PY'
import importlib.util, sys, tempfile
from pathlib import Path
script, inputs, rev, *excluded = sys.argv[1:]
spec = importlib.util.spec_from_file_location("cmux_tui_tree_key", script)
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
drop = {" ".join(e.split()) for e in excluded}
kept = [line for line in Path(inputs).read_text(encoding="utf-8").splitlines() if " ".join(line.split()) not in drop]
with tempfile.NamedTemporaryFile("w", suffix=".txt") as listed:
    listed.write("\n".join(kept) + "\n")
    listed.flush()
    module.INPUTS = Path(listed.name)
    print(module.tree_key(rev, "v2"))
PY
}

# The nightly's resolver: the newest commit within the last
# CMUX_TUI_TREE_SEARCH_COMMITS (default 50) commits of HEAD whose v2 tree is
# published and whose publishing commit's attested manifest carries the same
# cmux-tui sha256. It never waits: the tip's own tree may still be building
# (each feat-cmux-next push has its own cmux-tui-artifacts run since cx-73f2;
# before that a newer push replaced the pending run, nightly-next run 37464320457).
# Prints commit=, key=, source_commit= (the branch commit whose tree was
# used), tip_key=, behind= (commits) and behind_hours= lines, and appends them
# to GITHUB_STEP_SUMMARY. The nightly builds the app at source_commit, so app and
# daemon come from one commit. A tree more than CMUX_TUI_TREE_MAX_AGE_HOURS
# (default 24) behind the tip, or none in the window, fails: never ship stale.
# No commit needs a green "cmux-next Release compile (Xcode 26)": the nightly
# compiles the app at the resolved commit itself and publishes nothing when
# that fails, so the feed keeps its last good build (the same rule as the
# promote guard since #25786). Leo, 2026-10-26: "Skip the old nightly
# builds then we're jsut building from the tip" and "Just compile on
# Linux." CMUX_TUI_TREE_REQUIRE_RELEASE_GREEN, which nightly.yml set to make a
# fallback commit wait for that Mac job, is ignored with a notice: nightly-next
# run 40427307041 failed here when the only published tree in the window,
# fb384d011b85's, had no such job. Every skipped commit and its reason is
# listed on a miss.
# The tick's promotion walk (nightly-next-tick.yml) calls this resolver once per
# commit it walks back, and each call searched the same 50-commit window again:
# tick 45774766096 (2026-11-26) spent 366 s in its request step for 5 commits,
# 46-87 s each, almost all of it recomputing three tree keys per commit and probing
# the same ~39 unpublished trees. CMUX_TUI_TREE_PROBE_CACHE (a directory; set by
# default only inside that workflow, under its job's RUNNER_TEMP) keeps across the
# calls of one job:
#   - every commit's tree keys (a pure function of the commit and of the key script,
#     whose blob names the file), and
#   - each probe's verdict: a verified tree for good, "not published" for
#     CMUX_TUI_TREE_PROBE_CACHE_TTL seconds (default 300), so a tree that publishes
#     mid-tick is seen by the next tick at the latest. An unverifiable tree is
#     never kept. The nightly's second search after its wait never reads it.
if [[ -z "${CMUX_TUI_TREE_PROBE_CACHE+x}" && "${GITHUB_WORKFLOW_REF:-}" == */.github/workflows/nightly-next-tick.yml@* && -n "${RUNNER_TEMP:-}" ]]; then
  CMUX_TUI_TREE_PROBE_CACHE="$RUNNER_TEMP/cmux-tui-tree-probes"
fi
probe_cache_dir() {
  local dir="${CMUX_TUI_TREE_PROBE_CACHE:-}"
  [[ -n "$dir" ]] || return 1
  mkdir -p "$dir" 2>/dev/null || return 1
  printf '%s' "$dir"
}
# probe_cache_keys <rev>: prints the cached "v2 legacy..." keys of <rev>; 1 on a miss.
probe_cache_keys() {
  local dir file
  dir="$(probe_cache_dir)" || return 1
  file="$dir/keys-$(git -C "$repo_root" hash-object "$repo_root/scripts/ci/cmux_tui_tree_key.py" 2>/dev/null || echo none).tsv"
  [[ -f "$file" ]] || return 1
  awk -F '\t' -v r="$1" '$1 == r { print $2; found=1; exit } END { exit !found }' "$file"
}
probe_cache_put_keys() { # <rev> <keys...>
  local dir rev="$1"; shift
  dir="$(probe_cache_dir)" || return 0
  printf '%s\t%s\n' "$rev" "$*" >> "$dir/keys-$(git -C "$repo_root" hash-object "$repo_root/scripts/ci/cmux_tui_tree_key.py" 2>/dev/null || echo none).tsv" 2>/dev/null || true
}
probe_cache_file() {
  local dir
  dir="$(probe_cache_dir)" || return 1
  printf '%s/probes-%s-%s%s.tsv' "$dir" "$TARGET" "${CMUX_TUI_TREE_REQUIRE_X86_64:+x86_64-}" "$(printf '%s' "$BASE" | cksum | cut -d' ' -f1)"
}
# probe_cache_get <key>: prints "good <commit>" or "absent" for a usable verdict; 1 on a miss.
probe_cache_get() {
  local file now ttl
  file="$(probe_cache_file)" || return 1
  [[ -f "$file" ]] || return 1
  now="$(date +%s)" ttl="${CMUX_TUI_TREE_PROBE_CACHE_TTL:-300}"
  [[ "$ttl" =~ ^[0-9]+$ ]] || ttl=300
  awk -F '\t' -v k="$1" -v now="$now" -v ttl="$ttl" '
    $1 == k && $2 == "good" { v = "good " $3 }
    $1 == k && $2 == "absent" && now - $4 < ttl && v == "" { v = "absent" }
    END { if (v == "") exit 1; print v }' "$file"
}
probe_cache_put() { # <key> good <commit> | <key> absent
  local file
  file="$(probe_cache_file)" || return 0
  printf '%s\t%s\t%s\t%s\n' "$1" "$2" "${3:-}" "$(date +%s)" >> "$file" 2>/dev/null || true
}

# resolve_channel_tree <tip> <tip_time> <tip_key> <max_age_hours> <temp_dir>: the last look after a
# window miss (CMUX_TUI_TREE_CHANNEL_LOOK=1). The commit window counts commits, not hours: at about
# 60 merges an hour, 300 commits are 5 h. Nightly 46157002388 (2026-11-28, tip 1708b0ea) found no
# fallback when cmux-tui-artifacts builds had failed for 8 h: the newest published tree, c6cd14b5's,
# was 384 commits back, under the 24 h bound, and the nightly failed at "Bundle the cmux-tui client"
# after its 45 min wait. The channel pointer (channels/$CMUX_TUI_TREE_CHANNEL.json, default
# feat-cmux-next, moved by scripts/ci/cmux_tui_channel_keeper.py only to a published, daemon-tested
# tree) names one such tree at one read. It is used when its commit is in the tip's history (when the
# checkout has that history), within the age bound, and its tree verifies against the commit's
# manifest like every other candidate. Prints the same lines as the window search.
resolve_channel_tree() {
  local tip="$1" tip_time="$2" tip_key="$3" max_age="$4" dir="$5" channel commit key rev_time behind_hours behind
  channel="${CMUX_TUI_TREE_CHANNEL:-feat-cmux-next}"
  download "$BASE/channels/$channel.json?t=$(date +%s)" "$dir/channel.json" 2>/dev/null \
    || { echo "channel $channel: unreadable; no channel fallback" >&2; return 1; }
  read -r commit key < <(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("commit") or "-", d.get("key") or "-")' "$dir/channel.json" 2>/dev/null) || true
  [[ "${commit:-}" =~ ^[0-9a-f]{40}$ && "${key:-}" =~ ^[0-9a-f]{40}$ ]] \
    || { echo "channel $channel: no commit and key; no channel fallback" >&2; return 1; }
  if ! git cat-file -e "$commit^{commit}" 2>/dev/null; then
    git fetch --no-recurse-submodules -q --no-tags --depth=1 origin "$commit" 2>/dev/null || true
  fi
  rev_time="$(git log -1 --format=%ct "$commit" 2>/dev/null)" \
    || { echo "channel $channel: commit ${commit:0:12} is not readable here; no channel fallback" >&2; return 1; }
  if [[ "$(git rev-parse --is-shallow-repository)" != true ]] && ! git merge-base --is-ancestor "$commit" "$tip" 2>/dev/null; then
    echo "channel $channel: commit ${commit:0:12} is not in the history of the tip ${tip:0:12}; no channel fallback" >&2
    return 1
  fi
  behind_hours=$(( (tip_time - rev_time) / 3600 ))
  (( behind_hours < 0 )) && behind_hours=0
  if (( tip_time - rev_time > max_age * 3600 )); then
    echo "channel $channel: tree $key of ${commit:0:12} is ${behind_hours} h behind the tip (bound ${max_age} h); no channel fallback" >&2
    return 1
  fi
  if ! verify_published_key "$key" "$dir"; then
    echo "channel $channel: tree $key does not verify (manifest of ${verified_commit:-none}); no channel fallback" >&2
    return 1
  fi
  behind="$(git rev-list --count "$commit..$tip" 2>/dev/null || echo 0)"
  echo "resolved cmux-tui tree $key from the $channel channel (${commit:0:12}, $behind commits and $behind_hours h behind the tip ${tip:0:12}, tip tree ${tip_key:-unknown}); published by $verified_commit" >&2
  printf 'commit=%s\nkey=%s\nsource_commit=%s\ntip_key=%s\nbehind=%s\nbehind_hours=%s\n' "$verified_commit" "$key" "$commit" "$tip_key" "$behind" "$behind_hours"
  if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    {
      echo "### cmux-tui client"
      echo "- tree: \`$key\` from the \`$channel\` channel (tip tree \`${tip_key:-unknown}\`)"
      echo "- build commit (app and daemon): \`$commit\` ($behind commits and $behind_hours h behind the tip \`$tip\`)"
      echo "- publishing commit (manifest sha256 verified): \`$verified_commit\`"
    } >> "$GITHUB_STEP_SUMMARY"
  fi
}

resolve_newest_published_tree() {
  local limit max_age temp_dir rev rev_time tip_time behind_hours key candidate commit vrc tip tip_key behind=0 checked=0 distinct=0
  local bad_keys=" " good_keys=" " skips=""
  local i same_path skewed skipped_skew=0 same_paths=() tip_blobs=()
  local cached cached_keys legacy_keys
  if [[ -n "${CMUX_TUI_TREE_REQUIRE_RELEASE_GREEN:-}" ]]; then
    echo "notice: CMUX_TUI_TREE_REQUIRE_RELEASE_GREEN is ignored: the nightly's own compile is the gate (#25786), so a published tree needs no Mac Release compile" >&2
  fi
  limit="${CMUX_TUI_TREE_SEARCH_COMMITS:-50}"
  [[ "$limit" =~ ^[1-9][0-9]*$ ]] || { echo "error: CMUX_TUI_TREE_SEARCH_COMMITS must be a positive whole number" >&2; exit 2; }
  limit=$((10#$limit))
  max_age="${CMUX_TUI_TREE_MAX_AGE_HOURS:-24}"
  [[ "$max_age" =~ ^[1-9][0-9]*$ ]] || { echo "error: CMUX_TUI_TREE_MAX_AGE_HOURS must be a positive whole number" >&2; exit 2; }
  max_age=$((10#$max_age))
  tip="$(git rev-parse HEAD)"
  tip_time="$(git log -1 --format=%ct HEAD)"
  tip_key="$(tree_key HEAD 2>/dev/null || true)"
  # Never waits, but starts the tip's publisher when nothing publishes it, so
  # the next nightly can build the tip (CMUX_TUI_TREE_DISPATCH=1).
  if [[ "${CMUX_TUI_TREE_DISPATCH:-}" == 1 && -n "$tip_key" ]] && ! tree_published "$tip_key"; then
    ensure_tree_publisher "$tip_key" "$tip"
  fi
  # The nightly runs the TIP's workflow but checks out the resolved commit, so
  # that commit must carry the tip's copy of these paths (the workflow file):
  # otherwise the workflow calls scripts the build commit does not have.
  read -r -a same_paths < <(printf '%s\n' "${CMUX_TUI_TREE_SAME_PATHS:-}")
  for same_path in ${same_paths[@]+"${same_paths[@]}"}; do
    tip_blobs+=("$(git rev-parse -q --verify "HEAD:$same_path" 2>/dev/null || echo missing)")
  done
  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/cmux-tui-tree.XXXXXX")"
  # shellcheck disable=SC2064 # expand now: the trap must remove this temp dir
  trap "rm -rf '$temp_dir'" EXIT
  # HEAD is always first in a single-tip date-ordered walk. Probe it before
  # fetching any history: a verified tip needs no ancestor, especially on
  # a hosted RC runner with only a depth-64 checkout and a 300-commit window.
  local index revs=("$tip") ancestor
  for ((index = 0; index < limit; index++)); do
    if (( index == 1 )); then
      # Only a tip miss needs the history. Deepen this tip once, best effort;
      # a bare fetch --deepen would fetch every branch (#18698).
      if [[ "$(git rev-parse --is-shallow-repository)" == true ]] && (( $(git rev-list --count "$tip") < limit )); then
        git fetch --no-recurse-submodules -q --no-tags --deepen="$limit" origin "$tip" 2>/dev/null \
          || echo "warning: could not deepen the shallow checkout; searching the history it has" >&2
      fi
      # Preserve date order over both parents of merges, and exclude the
      # already-probed tip. Never fetch past the original candidate bound.
      while IFS= read -r ancestor; do
        [[ "$ancestor" == "$tip" ]] || revs+=("$ancestor")
      done < <(git rev-list --date-order --max-count="$limit" "$tip")
    fi
    (( index < ${#revs[@]} )) || break
    rev="${revs[$index]}"
    checked=$((checked + 1))
    rev_time="$(git log -1 --format=%ct "$rev")"
    behind_hours=$(( (tip_time - rev_time) / 3600 ))
    (( behind_hours < 0 )) && behind_hours=0
    if (( tip_time - rev_time > max_age * 3600 )); then
      echo "error: no published cmux-tui tree within ${max_age} h of the tip ${tip:0:12}: the newest candidate left, ${rev:0:12}, is ${behind_hours} h behind the tip (bound ${max_age} h, ${behind} commits). The nightly does not ship a stale build; publish a newer cmux-tui tree (pin-cmux-tui.sh --help)." >&2
      [[ -z "$skips" ]] || printf 'skipped commits, newest first:\n%s' "$skips" >&2
      exit 1
    fi
    skewed=""
    for ((i = 0; i < ${#tip_blobs[@]}; i++)); do
      if [[ "$(git rev-parse -q --verify "$rev:${same_paths[$i]}" 2>/dev/null || echo missing)" != "${tip_blobs[$i]}" ]]; then
        skewed="${same_paths[$i]}"; break
      fi
    done
    if [[ -n "$skewed" ]]; then
      echo "commit ${rev:0:12}: $skewed differs from the tip ${tip:0:12}; the tip's workflow cannot build it, skipping" >&2
      skips+="  ${rev:0:12}: $skewed differs from the tip"$'\n'
      skipped_skew=$((skipped_skew + 1)); behind=$((behind + 1)); continue
    fi
    if cached_keys="$(probe_cache_keys "$rev")"; then
      read -r key legacy_keys < <(printf '%s\n' "$cached_keys")
    else
      key="$(tree_key "$rev" 2>/dev/null)" || { skips+="  ${rev:0:12}: no tree key"$'\n'; behind=$((behind + 1)); continue; }
      legacy_keys="$(legacy_tree_key "$rev" | tr '\n' ' ')"
      probe_cache_put_keys "$rev" "$key" $legacy_keys
    fi
    # The v2 key first, then this commit's compatibility keys (v2-legacy, v1):
    # trees published before docs-only filtering exist only under those, and
    # they stay valid fallbacks for the nightly. key becomes the key actually
    # published, as fetch and resolve-commit report it.
    commit=""
    # When universal darwin binaries are required (RC / Intel builds), a commit's own
    # published manifest (built on rc/* or main with CMUX_TUI_DARWIN_X86_64=1) carries
    # both arm64 and x86_64 even if the shared tree/<key>/source.json was first written
    # by an arm64-only feat-cmux-next commit.
    if [[ "${CMUX_TUI_TREE_REQUIRE_X86_64:-}" == 1 ]] && verify_commit_manifest_universal "$rev" "$temp_dir"; then
      commit="$rev"
    fi
    for candidate in "$key" $legacy_keys; do
      [[ -z "$commit" ]] || break
      [[ "$candidate" =~ ^[0-9a-f]{40}$ ]] || continue
      [[ "$bad_keys" == *" $candidate "* ]] && continue
      # A verified tree is checked once.
      commit="$(tr ' ' '\n' < <(printf '%s\n' "$good_keys") | awk -F= -v k="$candidate" '$1 == k { print $2; exit }')"
      [[ -n "$commit" ]] && { key="$candidate"; break; }
      distinct=$((distinct + 1))
      vrc=0
      if cached="$(probe_cache_get "$candidate")"; then
        if [[ "$cached" == good\ * ]]; then verified_commit="${cached#good }"; else vrc=1; fi
      else
        verify_published_key "$candidate" "$temp_dir" || vrc=$?
        case "$vrc" in
          0) probe_cache_put "$candidate" good "$verified_commit" ;;
          1) probe_cache_put "$candidate" absent ;;
        esac
      fi
      if (( vrc == 1 )); then
        echo "tree $candidate (${rev:0:12}): not published" >&2
        bad_keys+="$candidate "; continue
      fi
      if (( vrc == 3 )); then
        echo "tree $candidate (${rev:0:12}): arm64-only (manifest of ${verified_commit:0:12} lacks cmux-tui-x86_64-apple-darwin); skipping" >&2
        skips+="  ${rev:0:12}: tree ${candidate:0:12} arm64-only (no x86_64-apple-darwin)"$'\n'
        bad_keys+="$candidate "; continue
      fi
      if (( vrc != 0 )); then
        echo "warning: tree $candidate (${rev:0:12}) is published, but the manifest of its commit ${verified_commit:0:12} does not carry its sha256 ${verified_sha:0:12} (manifest: ${verified_manifest_sha:-none}); skipping" >&2
        skips+="  ${rev:0:12}: tree ${candidate:0:12} unverifiable (manifest sha256 mismatch)"$'\n'
        bad_keys+="$candidate "; continue
      fi
      commit="$verified_commit"
      good_keys+="$candidate=$commit "
      key="$candidate"; break
    done
    if [[ -z "$commit" ]]; then
      skips+="  ${rev:0:12}: tree ${key:0:12} not published or unverifiable"$'\n'; behind=$((behind + 1)); continue
    fi
    echo "resolved cmux-tui tree $key from ${rev:0:12} ($behind commits and $behind_hours h behind the tip ${tip:0:12}, tip tree ${tip_key:-unknown}); published by $commit" >&2
    printf 'commit=%s\nkey=%s\nsource_commit=%s\ntip_key=%s\nbehind=%s\nbehind_hours=%s\n' "$commit" "$key" "$rev" "$tip_key" "$behind" "$behind_hours"
    if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
      {
        echo "### cmux-tui client"
        echo "- tree: \`$key\` (tip tree \`${tip_key:-unknown}\`)"
        echo "- build commit (app and daemon): \`$rev\` ($behind commits and $behind_hours h behind the tip \`$tip\`)"
        echo "- publishing commit (manifest sha256 verified): \`$commit\`"
      } >> "$GITHUB_STEP_SUMMARY"
    fi
    return 0
  done
  if [[ "${CMUX_TUI_TREE_CHANNEL_LOOK:-}" == 1 ]] && resolve_channel_tree "$tip" "$tip_time" "$tip_key" "$max_age" "$temp_dir"; then
    return 0
  fi
  echo "error: no published cmux-tui tree in the last $limit commits of ${tip:0:12} ($checked checked, $distinct distinct trees, $skipped_skew skipped because ${CMUX_TUI_TREE_SAME_PATHS:-no path} differs from the tip): no commit there has a tree under $BASE/tree/<key>/ whose publishing commit's manifest sha256 matches. Publish one (pin-cmux-tui.sh --help) or raise CMUX_TUI_TREE_SEARCH_COMMITS." >&2
  [[ -z "$skips" ]] || printf 'skipped commits, newest first:\n%s' "$skips" >&2
  exit 1
}

# resolve-newest-published as the nightly runs it: the search above, and on a miss
# one bounded wait for the publisher of the TIP's own tree, then the search again.
# A promotion can move nightly-next to a commit whose tree is still being built
# by a same-key run (nightly-next run 40445128409 missed tree bf6faf9c692f of
# 5d81874b330a, which owner run 40444370171 was building, and every older commit
# carried a different nightly.yml). A hit never waits. The wait is
# CMUX_TUI_TREE_TIP_WAIT_SECONDS: by default 3000 in nightly.yml (inside the
# resolver job's 75 min) and 0 everywhere else, so request-nightly-next.sh and
# the media workflow still look once. It runs only while a cmux-tui artifacts
# run for the tip, or an active run of the same tree, exists; it fails at once
# when none does (this job holds actions: read, so it starts no publisher), when
# the publisher ends without publishing, or when the bound is hit.
# Universal clients need the job-level verdict as well as the workflow state.
# The workflow can remain "active" while unrelated sibling jobs finish, even
# when every publisher is known unable to produce the required artifact.
# Reuse the retry/fallback-aware classifier; stalls and unreadable results
# are not terminal. Do not spend extra time waiting on API quota for this probe.
universal_artifacts_wait_state() {
  local sha="$1" state progress
  state="$(artifacts_runs_state "$sha")"
  if [[ "$state" == active ]]; then
    progress="$(CMUX_TUI_TREE_RATE_LIMIT_WAIT_SECONDS=0 artifacts_run_progress "$sha")"
    case "$progress" in
      failed\ *) state="ended $progress" ;;
    esac
  fi
  echo "$state"
}

resolve_newest_published_or_await_tip() {
  local wait_seconds rc=0 tip key state sha_file
  if [[ "${GITHUB_WORKFLOW_REF:-}" == */.github/workflows/nightly.yml@* ]]; then
    wait_seconds="${CMUX_TUI_TREE_TIP_WAIT_SECONDS:-3000}"
  else
    wait_seconds="${CMUX_TUI_TREE_TIP_WAIT_SECONDS:-0}"
  fi
  [[ "$wait_seconds" =~ ^[0-9]+$ ]] || { echo "error: CMUX_TUI_TREE_TIP_WAIT_SECONDS must be whole seconds" >&2; exit 2; }
  if (( wait_seconds == 0 )); then resolve_newest_published_tree; return 0; fi
  sha_file="$(mktemp "${TMPDIR:-/tmp}/cmux-tui-resolve.XXXXXX")"
  # A subshell with errexit of its own: the search exits on a miss.
  set +e
  (set -e; resolve_newest_published_tree) > "$sha_file"
  rc=$?
  set -e
  if (( rc == 0 )); then cat "$sha_file"; rm -f "$sha_file"; return 0; fi
  rm -f "$sha_file"
  (( rc == 1 )) || exit "$rc"
  tip="$(git -C "$repo_root" rev-parse HEAD)"
  key="$(tree_key HEAD)" || { echo "error: cannot compute the tree key of the tip ${tip:0:12}" >&2; exit 1; }
  if [[ "${CMUX_TUI_TREE_REQUIRE_X86_64:-}" == 1 ]]; then
    local wait_dir deadline waited=0 poll=20 check_every="${CMUX_TUI_TREE_RUN_CHECK_SECONDS:-300}" next_check
    wait_dir="$(mktemp -d "${TMPDIR:-/tmp}/cmux-tui-tip-x86.XXXXXX")"
    # Universal binaries can land as cmux-tui/$tip/manifest.json, cmux-tui/$tip/manifest-universal.json
    # (supplementing an arm64-only commit manifest from feat-cmux-next), or tree/$key/universal.json.
    universal_ready() {
      verify_commit_manifest_universal "$tip" "$wait_dir" || verify_published_key "$key" "$wait_dir"
    }
    if ! universal_ready; then
      state="$(universal_artifacts_wait_state "$tip")"
      if [[ "$state" != active && "$state" != unknown ]]; then
        rm -rf "$wait_dir"
        {
          echo "error: the tip ${tip:0:12} has no universal (arm64 + x86_64) cmux-tui manifest and no cmux-tui artifacts run is publishing it."
          case "$state" in
            none) echo "  No cmux-tui artifacts run exists for $tip." ;;
            *) echo "  Its runs ended without publishing a universal manifest: ${state#ended }." ;;
          esac
        } >&2
        exit 1
      fi
      echo "waiting up to ${wait_seconds}s for universal (arm64 + x86_64) cmux-tui manifest of tip ${tip:0:12} (artifacts runs: $state)" >&2
      deadline=$((SECONDS + wait_seconds))
      next_check=$((SECONDS + check_every))
      while ! universal_ready; do
        if (( SECONDS >= deadline )); then
          rm -rf "$wait_dir"
          echo "error: timed out after ${wait_seconds}s waiting for universal cmux-tui manifest of ${tip:0:12}" >&2
          exit 1
        fi
        if (( SECONDS >= next_check )); then
          state="$(universal_artifacts_wait_state "$tip")"
          if [[ "$state" != active && "$state" != unknown ]]; then
            rm -rf "$wait_dir"
            echo "error: cmux-tui artifacts run for ${tip:0:12} ended without publishing a universal manifest (${state#ended })" >&2
            exit 1
          fi
          next_check=$((SECONDS + check_every))
        fi
        sleep "$poll"
        waited=$((waited + poll))
      done
    fi
    rm -rf "$wait_dir"
    echo "the tip's universal cmux-tui manifest for ${tip:0:12} is published; resolving again" >&2
    CMUX_TUI_TREE_PROBE_CACHE="" resolve_newest_published_tree
    return 0
  fi
  if ! tree_published "$key"; then
    state="$(artifacts_runs_state "$tip")"
    # Fail fast only on a confirmed miss: the tip's runs read and none active, and
    # the recent runs list read with no same-tree run. An unreadable list waits.
    if [[ "$state" != active && "$state" != unknown && -z "$(active_publisher_for_key "$key")" ]]; then
      {
        echo "error: the tip ${tip:0:12}'s cmux-tui tree $key is not published and no cmux-tui artifacts run is publishing it, so the nightly has nothing to wait for."
        case "$state" in
          none) echo "  No cmux-tui artifacts run exists for $tip." ;;
          *) echo "  Its runs ended without publishing it: ${state#ended }." ;;
        esac
        echo "  This job holds actions: read only and starts no publisher. Start one, then re-run this nightly:"
        echo "    gh workflow run cmux-tui-artifacts.yml --repo ${GITHUB_REPOSITORY:-manaflow-ai/cmux} --ref feat-cmux-next"
        echo "  (or re-run the failed artifacts run for $tip)."
      } >&2
      exit 1
    fi
    echo "no older commit can be built; waiting up to ${wait_seconds}s for the publisher of the tip ${tip:0:12}'s tree $key (artifacts runs: $state)" >&2
    sha_file="$(mktemp "${TMPDIR:-/tmp}/cmux-tui-tip.XXXXXX")"
    CMUX_TUI_TREE_WAIT_SECONDS="$wait_seconds" CMUX_TUI_TREE_PUBLISHER_SHA="$tip" CMUX_TUI_TREE_DISPATCH="" \
      wait_for_tree "$key" "$sha_file" ""
    rm -f "$sha_file"
  fi
  echo "the tip's tree $key is published; resolving again" >&2
  CMUX_TUI_TREE_PROBE_CACHE="" resolve_newest_published_tree
}

# fetch_pinned <url> <sha256> <destination> <label>
fetch_pinned() {
  local url="$1" want="$2" dest="$3" label="$4" temp actual
  if [[ -f "$dest" && "$(sha256_of "$dest")" == "$want" ]]; then
    echo "pinned $label ${pin_commit:0:12} already present: $dest"
    return 0
  fi
  temp="$(mktemp "$(dirname "$dest")/.$label.XXXXXX")"
  if ! download "$url" "$temp"; then
    rm -f "$temp"
    echo "error: could not download the pinned $label from $url" >&2
    exit 1
  fi
  actual="$(sha256_of "$temp")"
  if [[ "$actual" != "$want" ]]; then
    rm -f "$temp"
    echo "error: $url has sha256 $actual, but $pin_file pins $want" >&2
    exit 1
  fi
  chmod 755 "$temp"
  # Rename into place: a rewritten Mach-O keeps a stale code signature.
  mv -f "$temp" "$dest"
  echo "fetched pinned $label ${pin_commit:0:12} to $dest"
}

fetch_pin() {
  read_pin
  local dir
  dir="$repo_root/cmux-tui/target/hosted/$pin_commit"
  mkdir -p "$dir"
  fetch_pinned "$pin_url" "$pin_sha256" "$dir/cmux-tui" cmux-tui
  if [[ -n "$pin_app_host_url" ]]; then
    fetch_pinned "$pin_app_host_url" "$pin_app_host_sha256" "$dir/cmux-app-host" cmux-app-host
  else
    rm -f "$dir/cmux-app-host"
  fi
  if [[ -n "$pin_cloud_server_url" ]]; then
    fetch_pinned "$pin_cloud_server_url" "$pin_cloud_server_sha256" "$dir/cmux-cloud-plugin" cmux-cloud-plugin
  else
    rm -f "$dir/cmux-cloud-plugin"
  fi
  # Its name before CMUX-938: cmux-cloud is the cmux Cloud CLI that people type.
  rm -f "$dir/cmux-cloud"
  if [[ -n "$pin_browser_host_url" ]]; then
    fetch_pinned "$pin_browser_host_url" "$pin_browser_host_sha256" "$dir/cmux-browser-host" cmux-browser-host
  else
    rm -f "$dir/cmux-browser-host"
  fi
  if [[ -n "$pin_agent_screen_detection_url" ]]; then
    fetch_pinned "$pin_agent_screen_detection_url" "$pin_agent_screen_detection_sha256" "$dir/cmux-agent-screen-detection" cmux-agent-screen-detection
  else
    rm -f "$dir/cmux-agent-screen-detection"
  fi
  if [[ -n "$pin_launch_preread_url" ]]; then
    fetch_pinned "$pin_launch_preread_url" "$pin_launch_preread_sha256" "$dir/cmux-launch-preread" cmux-launch-preread
  else
    rm -f "$dir/cmux-launch-preread"
  fi
}

cmd="${1:-}"
shift || true
case "$cmd" in
  pin)
    commit=""
    verified_run=""
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --commit) commit="${2:?}"; shift 2 ;;
        --verified-run) verified_run="${2:?}"; shift 2 ;;
        *) usage >&2; exit 2 ;;
      esac
    done
    [[ "$commit" =~ ^[0-9a-f]{40}$ ]] || { echo "error: pin needs --commit <40-hex sha>" >&2; exit 2; }
    temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/cmux-tui-pin.XXXXXX")"
    # shellcheck disable=SC2064 # expand now: the trap must remove this temp dir
    trap "rm -rf '$temp_dir'" EXIT
    manifest_url="$BASE/$commit/manifest.json"
    download "$manifest_url" "$temp_dir/manifest.json" || {
      echo "error: $manifest_url is not published; run the cmux-tui artifacts workflow on $commit (see --help)" >&2; exit 1; }
    read -r manifest_commit sha256 run app_host_sha256 cloud_server_sha256 browser_host_sha256 agent_screen_detection_sha256 launch_preread_sha256 < <(python3 - "$temp_dir/manifest.json" "cmux-tui-$TARGET" "cmux-tui-app-host-$TARGET" "cmux-tui-cloud-server-$TARGET" "cmux-tui-browser-host-$TARGET" "cmux-tui-agent-screen-detection-$TARGET" "cmux-tui-launch-preread-$TARGET" <<'PY'
import json, re, sys
m = json.load(open(sys.argv[1]))
run = re.search(r"/actions/runs/(\d+)", m.get("attestationUrl") or "")
binaries = m.get("binaries", {})
print(m.get("sourceCommit", ""), binaries.get(sys.argv[2], ""), run.group(1) if run else "-", binaries.get(sys.argv[3], "") or "-", binaries.get(sys.argv[4], "") or "-", binaries.get(sys.argv[5], "") or "-", binaries.get(sys.argv[6], "") or "-", binaries.get(sys.argv[7], "") or "-")
PY
)
    [[ "$run" == - ]] && run=""
    [[ "$app_host_sha256" == - ]] && app_host_sha256=""
    [[ "$cloud_server_sha256" == - ]] && cloud_server_sha256=""
    [[ "$browser_host_sha256" == - ]] && browser_host_sha256=""
    [[ "$agent_screen_detection_sha256" == - ]] && agent_screen_detection_sha256=""
    [[ "$launch_preread_sha256" == - ]] && launch_preread_sha256=""
    [[ "$manifest_commit" == "$commit" && "$sha256" =~ ^[0-9a-f]{64}$ ]] || {
      echo "error: $manifest_url does not describe cmux-tui-$TARGET for $commit" >&2; exit 1; }
    url="$BASE/$commit/cmux-tui-$TARGET"
    download "$url" "$temp_dir/cmux-tui"
    [[ "$(sha256_of "$temp_dir/cmux-tui")" == "$sha256" ]] || { echo "error: $url does not match its manifest" >&2; exit 1; }
    chmod 755 "$temp_dir/cmux-tui"
    version="$("$temp_dir/cmux-tui" --version 2>/dev/null | head -n 1 || true)"
    [[ "$version" == *"${commit:0:7}"* ]] || { echo "error: $url reports '$version', not commit $commit" >&2; exit 1; }
    app_host_url=""
    if [[ "$app_host_sha256" =~ ^[0-9a-f]{64}$ ]]; then
      app_host_url="$BASE/$commit/cmux-tui-app-host-$TARGET"
      download "$app_host_url" "$temp_dir/cmux-app-host"
      [[ "$(sha256_of "$temp_dir/cmux-app-host")" == "$app_host_sha256" ]] || {
        echo "error: $app_host_url does not match its manifest" >&2; exit 1; }
    else
      echo "note: $commit published no app host; the pin bundles none (apps unavailable)"
    fi
    cloud_server_url=""
    if [[ "$cloud_server_sha256" =~ ^[0-9a-f]{64}$ ]]; then
      cloud_server_url="$BASE/$commit/cmux-tui-cloud-server-$TARGET"
      download "$cloud_server_url" "$temp_dir/cmux-cloud-plugin"
      [[ "$(sha256_of "$temp_dir/cmux-cloud-plugin")" == "$cloud_server_sha256" ]] || {
        echo "error: $cloud_server_url does not match its manifest" >&2; exit 1; }
    else
      echo "note: $commit published no Cloud app server; the pin bundles none"
    fi
    browser_host_url=""
    if [[ "$browser_host_sha256" =~ ^[0-9a-f]{64}$ ]]; then
      browser_host_url="$BASE/$commit/cmux-tui-browser-host-$TARGET"
      download "$browser_host_url" "$temp_dir/cmux-browser-host"
      [[ "$(sha256_of "$temp_dir/cmux-browser-host")" == "$browser_host_sha256" ]] || {
        echo "error: $browser_host_url does not match its manifest" >&2; exit 1; }
    else
      echo "note: $commit published no cmux-browser-host; the pin bundles none"
    fi
    agent_screen_detection_url=""
    if [[ "$agent_screen_detection_sha256" =~ ^[0-9a-f]{64}$ ]]; then
      agent_screen_detection_url="$BASE/$commit/cmux-tui-agent-screen-detection-$TARGET"
      download "$agent_screen_detection_url" "$temp_dir/cmux-agent-screen-detection"
      [[ "$(sha256_of "$temp_dir/cmux-agent-screen-detection")" == "$agent_screen_detection_sha256" ]] || {
        echo "error: $agent_screen_detection_url does not match its manifest" >&2; exit 1; }
    else
      echo "note: $commit published no cmux-agent-screen-detection; the pin bundles none"
    fi
    launch_preread_url=""
    if [[ "$launch_preread_sha256" =~ ^[0-9a-f]{64}$ ]]; then
      launch_preread_url="$BASE/$commit/cmux-tui-launch-preread-$TARGET"
      download "$launch_preread_url" "$temp_dir/cmux-launch-preread"
      [[ "$(sha256_of "$temp_dir/cmux-launch-preread")" == "$launch_preread_sha256" ]] || {
        echo "error: $launch_preread_url does not match its manifest" >&2; exit 1; }
    else
      echo "note: $commit published no cmux-launch-preread; the pin bundles none"
    fi
    {
      echo "# Hosted cmux-tui that release and RC builds bundle (dogfood builds use the same-tree binary). Refresh: scripts/cmux-next/pin-cmux-tui.sh --help"
      echo "commit=$commit"
      echo "url=$url"
      echo "run=$run"
      [[ -n "$verified_run" ]] && echo "verified_run=$verified_run"
      echo "sha256=$sha256"
      if [[ -n "$app_host_url" ]]; then
        echo "app_host_url=$app_host_url"
        echo "app_host_sha256=$app_host_sha256"
      fi
      if [[ -n "$cloud_server_url" ]]; then
        echo "cloud_server_url=$cloud_server_url"
        echo "cloud_server_sha256=$cloud_server_sha256"
      fi
      if [[ -n "$browser_host_url" ]]; then
        echo "browser_host_url=$browser_host_url"
        echo "browser_host_sha256=$browser_host_sha256"
      fi
      if [[ -n "$agent_screen_detection_url" ]]; then
        echo "agent_screen_detection_url=$agent_screen_detection_url"
        echo "agent_screen_detection_sha256=$agent_screen_detection_sha256"
      fi
      if [[ -n "$launch_preread_url" ]]; then
        echo "launch_preread_url=$launch_preread_url"
        echo "launch_preread_sha256=$launch_preread_sha256"
      fi
    } > "$pin_file"
    echo "pinned $commit ($version)"
    cat "$pin_file"
    ;;
  fetch)
    mode_from_args "$@"
    [[ "$mode" == tree ]] && TARGET="$(host_tree_target)"
    if [[ "$mode" == tree ]]; then fetch_tree; else fetch_pin; fi
    ;;
  fetch-acpmux)
    [[ $# -eq 0 ]] || { echo "error: fetch-acpmux does not accept pin mode" >&2; exit 2; }
    fetch_tree_acpmux
    ;;
  path)
    mode_from_args "$@"
    [[ "$mode" == tree ]] && TARGET="$(host_tree_target)"
    if [[ "$mode" == tree ]]; then
      echo "$(tree_dir "$(checkout_tree_key)")/$(tree_binary_file)"
    else
      read_pin
      echo "$repo_root/cmux-tui/target/hosted/$pin_commit/cmux-tui"
    fi
    ;;
  app-host-path)
    mode_from_args "$@"
    [[ "$mode" == tree ]] && TARGET="$(host_tree_target)"
    if [[ "$mode" == tree ]]; then
      echo "$(tree_dir "$(checkout_tree_key)")/cmux-app-host"
    else
      read_pin
      echo "$repo_root/cmux-tui/target/hosted/$pin_commit/cmux-app-host"
    fi
    ;;
  cloud-server-path)
    mode_from_args "$@"
    [[ "$mode" == tree ]] && TARGET="$(host_tree_target)"
    if [[ "$mode" == tree ]]; then
      echo "$(tree_dir "$(checkout_tree_key)")/cmux-cloud-plugin"
    else
      read_pin
      echo "$repo_root/cmux-tui/target/hosted/$pin_commit/cmux-cloud-plugin"
    fi
    ;;
  acpmux-path)
    # Tree mode only: a pin fetch brings no acpmux.
    TARGET="$(host_tree_target)"
    echo "$(tree_dir "$(checkout_tree_key)")/acpmux$(exe_suffix)"
    ;;
  browser-host-path)
    mode_from_args "$@"
    [[ "$mode" == tree ]] && TARGET="$(host_tree_target)"
    if [[ "$mode" == tree ]]; then
      echo "$(tree_dir "$(checkout_tree_key)")/cmux-browser-host"
    else
      read_pin
      echo "$repo_root/cmux-tui/target/hosted/$pin_commit/cmux-browser-host"
    fi
    ;;
  agent-screen-detection-path)
    mode_from_args "$@"
    [[ "$mode" == tree ]] && TARGET="$(host_tree_target)"
    if [[ "$mode" == tree ]]; then
      echo "$(tree_dir "$(checkout_tree_key)")/cmux-agent-screen-detection"
    else
      read_pin
      echo "$repo_root/cmux-tui/target/hosted/$pin_commit/cmux-agent-screen-detection"
    fi
    ;;
  launch-preread-path)
    mode_from_args "$@"
    [[ "$mode" == tree ]] && TARGET="$(host_tree_target)"
    if [[ "$mode" == tree ]]; then
      echo "$(tree_dir "$(checkout_tree_key)")/cmux-launch-preread"
    else
      read_pin
      echo "$repo_root/cmux-tui/target/hosted/$pin_commit/cmux-launch-preread"
    fi
    ;;
  resolve-commit)
    resolve_tree_commit
    ;;
  resolve-newest-published)
    resolve_newest_published_or_await_tip
    ;;
  verify-key)
    verify_key_command "${1:-}"
    ;;
  runs-state)
    [[ "${1:-}" =~ ^[0-9a-f]{40}$ ]] || { echo "error: runs-state takes a 40-hex commit" >&2; exit 2; }
    artifacts_runs_state "$1"
    ;;
  active-publisher)
    [[ "${1:-}" =~ ^[0-9a-f]{40}$ ]] || { echo "error: active-publisher takes a 40-hex tree key" >&2; exit 2; }
    active_publisher_for_key "$1"
    ;;
  run-progress)
    [[ "${1:-}" =~ ^[0-9a-f]{40}$ ]] || { echo "error: run-progress takes a 40-hex commit" >&2; exit 2; }
    artifacts_run_progress "$1"
    ;;
  tree-publisher)
    [[ "${1:-}" =~ ^[0-9a-f]{40}$ ]] || { echo "error: tree-publisher takes a 40-hex tree key" >&2; exit 2; }
    for candidate in "${@:2}"; do
      [[ "$candidate" =~ ^[0-9a-f]{40}$ ]] || { echo "error: tree-publisher candidate $candidate is not a 40-hex commit" >&2; exit 2; }
    done
    tree_publisher "$@"
    ;;
  resolve-exact)
    resolve_exact_tree
    ;;
  same-daemon-key)
    same_daemon_key
    ;;
  fallback-key)
    # A head that changes no tree input (its key equals its base's) tests the
    # same cmux-tui as that base, so an older published tree stands in for an
    # unpublished one. A commit on the base compares with its first parent.
    # Fleet steps check out the ref at depth 1 with no branch refs: fetch the
    # base and deepen both to CMUX_TUI_TREE_SEARCH_COMMITS so the merge base,
    # the parent and the published tree's commit are in the history.
    # The fleet worker's checkout is a git init fetched from the repository URL,
    # with no origin remote: fetch from CMUX_TUI_TREE_FALLBACK_REMOTE then.
    fallback_base="${CMUX_TUI_TREE_FALLBACK_BASE:-origin/feat-cmux-next}"
    fallback_depth="${CMUX_TUI_TREE_SEARCH_COMMITS:-50}"
    fallback_remote=origin
    git -C "$repo_root" remote get-url origin >/dev/null 2>&1 \
      || fallback_remote="${CMUX_TUI_TREE_FALLBACK_REMOTE:-https://github.com/manaflow-ai/cmux.git}"
    fallback_refs=()
    if [[ "$fallback_base" == origin/* ]] \
        && ! git -C "$repo_root" rev-parse -q --verify "$fallback_base^{commit}" >/dev/null; then
      fallback_refs+=("+refs/heads/${fallback_base#origin/}:refs/remotes/$fallback_base")
    fi
    if [[ "$(git -C "$repo_root" rev-parse --is-shallow-repository)" == true ]]; then
      fallback_refs+=("$(git -C "$repo_root" rev-parse HEAD)")
      [[ -z "$(git -C "$repo_root" rev-parse -q --verify "$fallback_base^{commit}")" ]] \
        || fallback_refs+=("+refs/heads/${fallback_base#origin/}:refs/remotes/$fallback_base")
      git -C "$repo_root" fetch --no-recurse-submodules -q --no-tags --depth="$fallback_depth" "$fallback_remote" "${fallback_refs[@]}" \
        || echo "fallback-key: could not deepen the shallow checkout; using the history it has" >&2
    elif (( ${#fallback_refs[@]} )); then
      git -C "$repo_root" fetch --no-recurse-submodules -q --no-tags "$fallback_remote" "${fallback_refs[@]}" \
        || echo "fallback-key: could not fetch $fallback_base" >&2
    fi
    if ! fallback_rev="$(git -C "$repo_root" merge-base HEAD "$fallback_base" 2>/dev/null)"; then
      echo "fallback-key: no merge base of HEAD and $fallback_base in the last $fallback_depth commits" >&2
      exit 1
    fi
    if [[ "$fallback_rev" == "$(git -C "$repo_root" rev-parse HEAD)" ]] \
        && ! fallback_rev="$(git -C "$repo_root" rev-parse -q --verify HEAD^1)"; then
      echo "fallback-key: HEAD is on $fallback_base and its parent is not in the checkout" >&2
      exit 1
    fi
    if [[ "$(tree_key HEAD)" != "$(tree_key "$fallback_rev")" ]]; then
      echo "fallback-key: HEAD changes a cmux-tui tree input since ${fallback_rev:0:12}; no fallback tree" >&2
      exit 1
    fi
    resolved="$(CMUX_TUI_TREE_DISPATCH='' GITHUB_STEP_SUMMARY='' resolve_newest_published_tree)" || exit 1
    awk -F= '$1 == "key" { print $2 }' < <(printf '%s\n' "$resolved") | grep .
    ;;
  wait)
    wait_for_checkout_tree
    ;;
  probe)
    probe_checkout_tree
    ;;
  local-build)
    local_build_matches "${1:-}"
    ;;
  key)
    rev=""
    version=v2
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --rev) rev="${2:?--rev needs a revision}"; shift 2 ;;
        --version) version="${2:?--version needs v1 or v2}"; shift 2 ;;
        *) usage >&2; exit 2 ;;
      esac
    done
    if [[ -z "$rev" && "$version" == v2 ]]; then checkout_tree_key; exit 0; fi
    tree_key_of "$version" "${rev:-HEAD}"
    ;;
  show)
    read_pin
    echo "tree key=$(tree_key HEAD) url=$BASE/tree/$(tree_key HEAD)/cmux-tui-$TARGET"
    echo "pin commit=$pin_commit run=$pin_run sha256=$pin_sha256 url=$pin_url"
    ;;
  -h|--help) usage ;;
  *) usage >&2; exit 2 ;;
esac
