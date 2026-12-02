#!/usr/bin/env bash
# Put any pull request, branch or commit of the cmux-next iPhone app on your phone as "cmux Dev":
# the iPhone twin of `cmux app try PR` (cmuxterm-hq docs/design/ios-dev-channels.md).
#
#   cmux-next-ios/scripts/try.sh <PR number|PR URL|branch|sha|.> [--device-id UDID] [--target-worker W]
#       [--backend ORIGIN] [--sign-in] [--urgent] [--mac-build] [--sdk 26|27] [--dry-run]
#   cmux-next-ios/scripts/try.sh status      what cmux Dev runs on each phone, and the last tries' times
#   cmux-next-ios/scripts/try.sh list        the open iPhone pull requests to try, as JSON (cmux.ios-try.list.v1):
#       number, title, author, head, updated_at, draft, and build: ahead (built ahead by
#       cmux-next-ios-try-ahead.yml), building, failed, cached (on this Mac) or none. The Try a pull request
#       picker in cmux Dev (Settings > Developer) reads it through the paired Mac's hostd (`try-pr` service).
#
# Leo, 2026-11-21: "what is a dev build of iPhone? ... if I want to just have a bunch of fucking YOLO
# patches in to my fucking app? Like how do I get them in?"
#
# cmux Dev is one app, bundle dev.cmux.mobile.dev, beside the INTERNAL TestFlight app and every tagged
# dev build. Every try installs over the last one, so its sign-in and its pairing with your NIGHTLY
# Mac stay: it has no dev tag (no X-Cmux-Build-Space), so it shows your real data, as the shared Demo
# build does. It is the Demo configuration (optimized, with Settings > Developer). No production push:
# that needs a TestFlight build (the INTERNAL app keeps it).
#
# In order, from a Mac with the phone attached (USB, or the same network once paired in Xcode):
#  1. Resolves the target to one pushed commit (a PR's head, a branch's tip; `.` is this checkout's
#     HEAD, which must be pushed).
#  2. Gets that commit's cmux Dev device app (nothing builds here): from this Mac's cache, else the Linux build
#     pool (`cmux-ci ios-build --what device-app --tag dev --sdk 27`: no fleet Mac, no queue to speak of; --sdk
#     picks the iOS SDK, default 27, the shipped app's), else one fleet simulator step
#     (scripts/ci/cmux-next-ios-sim.sh try: the unsigned device app alone, no simulator), keyed by
#     the commit, so a rerun or a second Mac reattaches to the same step. The fleet step is the fallback when the
#     Linux build is not there (a cmux-ci client without device-app), gives no verdict or fails, and the run says
#     why; --mac-build goes to it first. A cached app made by another route or SDK than the one asked for
#     (--mac-build, --sdk) is built again.
#     A commit whose cmux-next-ios-sim.sh predates the try mode (read before sending) builds through
#     the older handoff mode with tag dev instead (same bundle id; it carries the dev:dev build space until the PR
#     takes feat-cmux-next with the try mode) and the report says so. A cold build waits in the
#     simulator queue (13+ min behind 30 steps on 2026-11-21); --urgent puts it first (cmux-ci run
#     --urgent, logged with a reason): only for the person waiting on their phone.
#  3. On every connected iPhone of this Mac's person (scripts/lib/iphone-review-targets.sh: an
#     unknown Wi-Fi-only phone is skipped; --device-id for one): signs a
#     copy with this Mac's Apple Development identity (sign_device_app.py: the team wildcard
#     profile covers dev.cmux.mobile.dev), installs it through the sanctioned install and launches
#     it. --sign-in launches it signed in with the `personal` profile (the first install needs it
#     once; later tries keep the session). --backend ORIGIN points it at another Cloud backend on
#     launch (a `preview-N`, a tailnet stack), as review.sh --backend does; the app keeps it.
#  4. Prints where the app was built (route and iOS SDK) and one line per phone with each phase's seconds, and
#     appends the run (route and SDK included) to ~/Library/Application Support/cmux-dev/cnx-ios-try/history.jsonl
#     (`try.sh status` reads it, with cold Linux and fleet Mac builds apart).
#
# Exits 0 when every phone has the commit, 1 when a phone or the build failed, 2 on a usage error.
# Its Linux tests: python3 ios/tests/test_cnx_review.py (TryScriptTests).
set -euo pipefail

TRY_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# review.sh's helpers (fleet, safe unzip, signing, the phones); its main does not run when sourced.
# shellcheck source=cmux-next-ios/scripts/review.sh
source "$TRY_SCRIPT_DIR/review.sh"

TRY_BUNDLE_ID=dev.cmux.mobile.dev
TRY_REPO="${CNX_TRY_REPO:-manaflow-ai/cmux}"
TRY_HOME="${CNX_TRY_HOME:-$HOME/Library/Application Support/cmux-dev/cnx-ios-try}"
TRY_URGENT=0 TRY_TARGET="" TRY_SIGN_IN=0 TRY_DRY_RUN=0 TRY_HOW="" TRY_NOTE=""
# How this run got the app (linux, mac or cache), its iOS SDK, and why the Linux build was not used.
TRY_ROUTE="" TRY_SDK="" TRY_FALLBACK=""

try_usage() { awk 'NR > 1 && !/^#/ { exit } NR > 1' "$0"; }
# The route flags a retry keeps (--mac-build, --sdk).
try_flags() {
  [[ "${IPHONE_MAC_BUILD:-0}" -eq 0 ]] || printf ' --mac-build'
  [[ "${IPHONE_SDK_SET:-0}" -eq 0 ]] || printf ' --sdk %s' "$IPHONE_SDK"
}
try_die() { echo "try.sh: $*" >&2; exit 2; }
now_s() { /usr/bin/python3 -c 'import time; print(f"{time.time():.1f}")'; }
since() { /usr/bin/python3 -c "import sys,time; print(f'{time.time()-float(sys.argv[1]):.0f}')" "$1"; }

# The target as one full commit id, and words for the report (TRY_LABEL).
try_resolve() {
  local target="$1" n=""
  case "$target" in
    .)
      cd "$REPO_ROOT"
      [[ -z "$(git status --porcelain --ignore-submodules=untracked)" ]] || try_die "commit every change first: the fleet builds the pushed HEAD"
      SHA="$(git rev-parse HEAD)"
      head_pushed || try_die "push HEAD ($SHA) first: the fleet builds the pushed commit"
      TRY_LABEL="this checkout (${SHA:0:12})" ;;
    https://github.com/*/pull/*) n="${target##*/pull/}"; n="${n%%[/#?]*}" ;;
    \#[0-9]*|[0-9]|[0-9][0-9]|[0-9][0-9][0-9]|[0-9][0-9][0-9][0-9]|[0-9][0-9][0-9][0-9][0-9]|[0-9][0-9][0-9][0-9][0-9][0-9]) n="${target#\#}" ;;
    *)
      if [[ "$target" =~ ^[0-9a-f]{40}$ ]]; then
        SHA="$target" TRY_LABEL="commit ${SHA:0:12}"
      else
        SHA="$(git -C "$REPO_ROOT" ls-remote origin "refs/heads/$target" | awk 'NF { print $1; exit }')"
        [[ "$SHA" =~ ^[0-9a-f]{40}$ ]] || try_die "no branch '$target' on origin (give a PR number, a branch or a full commit id)"
        TRY_LABEL="branch $target (${SHA:0:12})"
      fi ;;
  esac
  if [[ -n "$n" ]]; then
    [[ "$n" =~ ^[0-9]+$ ]] || try_die "not a pull request number: $target"
    SHA="$(gh pr view "$n" -R "$TRY_REPO" --json headRefOid --jq .headRefOid 2>/dev/null)" ||
      try_die "could not read PR #$n's head (gh pr view $n -R $TRY_REPO)"
    [[ "$SHA" =~ ^[0-9a-f]{40}$ ]] || try_die "PR #$n has no head commit"
    TRY_LABEL="PR #$n (${SHA:0:12})"
  fi
}

# The fleet step for SHA: try (cmux Dev, device only), else handoff tag=dev for an older script.
try_fleet() {
  local mode="$1" args
  # The fallback's phone sits in dev:dev. That is no tagged build's space only while every tag entry point
  # (scripts/lib/mobile-attach.sh cmux_attach_validate_dev_tag: reload.sh, review.sh, the simulator handoff)
  # refuses the tag dev; were it a usable tag, a Mac tagged dev would take this phone for its own.
  [[ "$mode" != handoff ]] || cmux_attach_tag_reserved dev ||
    try_die "the handoff fallback builds cmux Dev in build space dev:dev, which only stays apart while tag dev is reserved (CMUX_ATTACH_RESERVED_TAGS in scripts/lib/mobile-attach.sh)"
  args=(run --class simulator --script scripts/ci/cmux-next-ios-sim.sh --ref "$SHA" --artifact artifacts/ios-sim/evidence.zip
    --no-supersede --key "cnx-ios-try-$mode-${SHA:0:12}$(try_attempt_suffix "$mode")")
  # Through the controller's shots form until it lists the modes (cmux-next-ios-sim.sh header).
  if [[ "$mode" == try ]]; then args+=(--arg shots --arg try=dev); else args+=(--arg shots --arg handoff=dev); fi
  [[ -z "$TARGET_WORKER" ]] || args+=(--target-worker "$TARGET_WORKER")
  [[ $TRY_URGENT -eq 0 ]] || args+=(--urgent --reason "try.sh: $TRY_LABEL on the person's iPhone as cmux Dev; they are waiting")
  echo "==> cmux Dev for $TRY_LABEL: fleet step cmux-next-ios-sim.sh $mode (log: $STATE/fleet-$mode.log)"
  cmux_ci "${args[@]}" >"$STATE/fleet-$mode.log" 2>"$STATE/fleet-$mode.err"
}

# A failed step's key would hand back that failure on every rerun: each failure bumps the attempt.
try_attempt_suffix() {
  local n
  n="$(cat "$STATE/attempt-$1" 2>/dev/null || true)"
  [[ ! "$n" =~ ^[1-9][0-9]*$ ]] || printf -- '-r%s' "$n"
}
try_bump_attempt() {
  local n
  n="$(cat "$STATE/attempt-$1" 2>/dev/null || true)"
  [[ "$n" =~ ^[0-9]+$ ]] || n=0
  printf '%s\n' "$((n + 1))" >"$STATE/attempt-$1"
}

# Which fleet mode SHA's cmux-next-ios-sim.sh has: try, or handoff for a commit from before it. An older
# script would read `shots try=dev` as a screenshot scene and build no device app, so it is read first:
# from this clone when it has the commit, else GitHub's contents API. Neither read: unknown, which fails clearly
# (guessing try would queue a step an older script turns into screenshots).
try_script_mode() {
  local text=""
  text="$(git -C "$REPO_ROOT" show "$SHA:scripts/ci/cmux-next-ios-sim.sh" 2>/dev/null)" ||
    text="$(gh api -H 'Accept: application/vnd.github.raw' \
      "repos/$TRY_REPO/contents/scripts/ci/cmux-next-ios-sim.sh?ref=$SHA" 2>/dev/null)" || text=""
  if [[ -z "$text" ]]; then echo unknown
  elif [[ "$text" != *'try=dev'* ]]; then echo handoff
  else echo try; fi
}

# One run per commit on this Mac: \$STATE (device.part, ios.zip, phone-*) is shared, so a second run for the
# same commit waits up to TRY_LOCK_WAIT seconds, then stops with the holder's pid. A holder that died is taken over.
try_lock() {
  local lock="$STATE.lock" waited=0 holder
  while ! mkdir "$lock" 2>/dev/null; do
    holder="$(cat "$lock/pid" 2>/dev/null || true)"
    if [[ "$holder" =~ ^[0-9]+$ ]] && ! kill -0 "$holder" 2>/dev/null; then
      rm -rf "$lock"; continue
    fi
    if (( waited >= ${TRY_LOCK_WAIT:-900} )); then
      try_die "another try.sh for $SHA is running on this Mac (pid ${holder:-unknown}, $lock); rerun when it ends"
    fi
    (( waited == 0 )) && echo "try.sh: another try.sh for $SHA is running (pid ${holder:-unknown}); waiting for it" >&2
    sleep 5; waited=$((waited + 5))
  done
  printf '%s\n' "$$" >"$lock/pid"
  trap 'rm -rf "$STATE.lock"' EXIT
}

# The cached app for SHA, unless this run asks for another route or SDK than the one that made it ($STATE/route,
# $STATE/sdk; a cache from before the Linux route came from a fleet Mac).
try_cache_usable() {
  [[ -d "$STATE/device/CmuxMobileApp.app" ]] || return 1
  local route sdk
  route="$(cat "$STATE/route" 2>/dev/null || echo mac)"
  sdk="$(cat "$STATE/sdk" 2>/dev/null || true)"
  [[ -n "$sdk" ]] || sdk="$(app_sdk "$STATE/device/CmuxMobileApp.app")"
  if [[ "$IPHONE_MAC_BUILD" -eq 1 && "$route" != mac ]]; then
    echo "==> cmux Dev for $TRY_LABEL: the cached app came from the Linux build pool; --mac-build builds it on a fleet Mac"
    return 1
  fi
  if [[ "$IPHONE_MAC_BUILD" -eq 0 && "$IPHONE_SDK_SET" -eq 1 && "${sdk%%.*}" != "$IPHONE_SDK" ]]; then
    echo "==> cmux Dev for $TRY_LABEL: the cached app has iOS SDK $sdk; --sdk $IPHONE_SDK builds it again"
    return 1
  fi
  TRY_ROUTE=cache TRY_SDK="$sdk"
}

# The unsigned cmux Dev app for SHA at $STATE/device/CmuxMobileApp.app (cached per commit): the Linux build pool
# first (tag dev), else the fleet Mac step, saying why.
try_get_app() {
  if try_cache_usable; then
    TRY_HOW="cached on this Mac ($(cat "$STATE/how" 2>/dev/null || echo fleet))"
    return 0
  fi
  if [[ "$IPHONE_MAC_BUILD" -eq 0 ]]; then
    local work="$STATE/linux-sdk$IPHONE_SDK"
    if linux_build dev "$TRY_BUNDLE_ID" "$work" && linux_unpack "$work" "$TRY_BUNDLE_ID" "$STATE/device"; then
      rm -f "$work/out/CmuxMobileApp-device-unsigned.app.zip"  # unpacked into the cache
      TRY_ROUTE=linux TRY_SDK="$LINUX_SDK" TRY_HOW="$(linux_words)"
      printf '%s\n' "$TRY_HOW" >"$STATE/how"
      printf 'linux\n' >"$STATE/route"
      printf '%s\n' "$LINUX_SDK" >"$STATE/sdk"
      rm -f "$STATE/note"
      return 0
    fi
    TRY_FALLBACK="$LINUX_WHY"
    echo "==> cmux Dev for $TRY_LABEL: $LINUX_WHY; building it on a fleet Mac instead (--mac-build goes there first)"
  fi
  local mode step zip
  mode="$(try_script_mode)"
  if [[ "$mode" == unknown ]]; then
    TRY_FAIL="could not read $SHA's scripts/ci/cmux-next-ios-sim.sh (not in this clone, and GitHub's contents API did not answer), so its fleet mode is unknown; git fetch origin, or check gh auth, then rerun"
    return 1
  fi
  if [[ "$mode" == handoff ]]; then
    TRY_NOTE="built by the handoff mode (this commit's cmux-next-ios-sim.sh predates the try mode): cloud build space dev:dev, not your real data, until the PR takes feat-cmux-next"
  fi
  local sent=0
  try_fleet "$mode" && sent=1
  # A key that names another step (the ahead build's, cancelled by a newer head's run: "409: step_key already names a
  # different step") is refused outright: the tap goes out once more under the next key instead of failing.
  if [[ $sent -eq 0 ]] && grep -q "already names a different step" "$STATE/fleet-$mode.err" 2>/dev/null; then
    try_bump_attempt "$mode"
    echo "==> the fleet key for $TRY_LABEL names an earlier step; sending it again under the next key"
    try_fleet "$mode" && sent=1
  fi
  if [[ $sent -eq 0 ]]; then
    try_bump_attempt "$mode"
    if grep -q "is not the reviewed version" "$STATE/fleet-$mode.err" "$STATE/fleet-$mode.log" 2>/dev/null; then
      TRY_FAIL="the fleet runs only a reviewed cmux-next-ios-sim.sh, and this commit's is not one (it changes the script); merge feat-cmux-next into the PR or try a commit whose script is on feat-cmux-next"
    else
      TRY_FAIL="the fleet build failed ($(tail -n 1 "$STATE/fleet-$mode.err" 2>/dev/null); $STATE/fleet-$mode.err)"
    fi
    return 1
  fi
  step="$(sed -n 's/^cmux-ci: step \([0-9a-f]\{24\}\).*/\1/p' "$STATE/fleet-$mode.err" | tail -n 1)"
  [[ -n "$step" ]] || { TRY_FAIL="the fleet printed no step id ($STATE/fleet-$mode.err)"; return 1; }
  rm -f "$STATE/ios.zip"
  cmux_ci artifact "$step" "$STATE/ios.zip" >/dev/null || { TRY_FAIL="step $step passed but its artifact did not download"; return 1; }
  safe_unzip "$STATE/ios.zip" "$STATE/ios" >/dev/null 2>&1 || { TRY_FAIL="step $step's artifact is not a safe zip"; return 1; }
  zip="$STATE/ios/CmuxMobileApp-Dev-device-unsigned.app.zip"
  [[ -f "$zip" ]] || zip="$STATE/ios/CmuxMobileApp-Demo-device-unsigned.app.zip"
  [[ -f "$zip" ]] || { TRY_FAIL="step $step's artifact has no device app ($mode mode)"; return 1; }
  # Unzip beside the cache and move it in only once the bundle id checks, so a run that dies midway never
  # leaves a partial or wrong app that the next run's cache check (a directory test) would install.
  rm -rf "$STATE/device.part"
  safe_unzip "$zip" "$STATE/device.part" >/dev/null 2>&1 || { rm -rf "$STATE/device.part"; TRY_FAIL="step $step's device app is not a safe zip"; return 1; }
  local bid
  bid="$(app_bundle_id "$STATE/device.part/CmuxMobileApp.app")"
  [[ "$bid" == "$TRY_BUNDLE_ID" ]] || { rm -rf "$STATE/device.part"; TRY_FAIL="step $step built $bid, not $TRY_BUNDLE_ID"; return 1; }
  rm -rf "$STATE/device" && mv "$STATE/device.part" "$STATE/device"
  TRY_ROUTE=mac TRY_SDK="$(app_sdk "$STATE/device/CmuxMobileApp.app")"
  TRY_HOW="fleet Mac step $step ($mode mode), iOS SDK $TRY_SDK"
  printf '%s\n' "$TRY_HOW" >"$STATE/how"
  printf 'mac\n' >"$STATE/route"
  printf '%s\n' "$TRY_SDK" >"$STATE/sdk"
  [[ -z "$TRY_NOTE" ]] || printf '%s\n' "$TRY_NOTE" >"$STATE/note"
}

# Sign, install and launch on one phone; TRY_LINE or TRY_REASON.
try_phone() {
  local udid="$1" label="$2" app t sign_s install_s launch_s
  TRY_REASON=""
  app="$STATE/phone-$udid/CmuxMobileApp.app"
  rm -rf "$STATE/phone-$udid"
  mkdir -p "$STATE/phone-$udid"
  ditto "$STATE/device/CmuxMobileApp.app" "$app"
  t="$(now_s)"
  if ! sign_app --app "$app" --checkout "$REPO_ROOT" --team "$TEAM" --device "$udid" \
      >"$STATE/phone-$udid/signed.json" 2>"$STATE/phone-$udid/sign.err"; then
    TRY_REASON="signing failed: $(sed 's/^sign_device_app: //' "$STATE/phone-$udid/sign.err" | tail -n 1)"
    return 1
  fi
  sign_s="$(since "$t")"; t="$(now_s)"
  "$REPO_ROOT/scripts/ios-device-process.sh" terminate-installed --device-id "$udid" --bundle-id "$TRY_BUNDLE_ID" >/dev/null 2>&1 || true
  # The sanctioned install: the marker lets the local-build-guards devicectl interceptor tell it from a raw install.
  if ! CMUX_SANCTIONED_IPHONE_INSTALL=1 xcrun devicectl device install app --device "$udid" "$app" \
      >"$STATE/phone-$udid/install.log" 2>&1; then
    TRY_REASON="install failed ($(tail -n 1 "$STATE/phone-$udid/install.log"); locked, or Developer Mode off?)"
    return 1
  fi
  install_s="$(since "$t")"; t="$(now_s)"
  if ! (
    unset DEVICECTL_CHILD_CMUX_MOBILE_STACK_EMAIL DEVICECTL_CHILD_CMUX_MOBILE_STACK_PASSWORD DEVICECTL_CHILD_CMUX_NEXT_CLOUD_BACKEND
    [[ -z "$BACKEND_URL" ]] || export DEVICECTL_CHILD_CMUX_NEXT_CLOUD_BACKEND="$BACKEND_URL"
    # In the environment, never on a command line (ps would show it).
    if [[ $TRY_SIGN_IN -eq 1 ]]; then
      export DEVICECTL_CHILD_CMUX_MOBILE_STACK_EMAIL="$PERSONAL_EMAIL" DEVICECTL_CHILD_CMUX_MOBILE_STACK_PASSWORD="$PERSONAL_PASSWORD"
    fi
    exec xcrun devicectl device process launch --terminate-existing --device "$udid" "$TRY_BUNDLE_ID" >/dev/null 2>&1
  ); then
    TRY_REASON="installed, but it did not launch (is the phone locked? unlock it and open cmux Dev)"
    return 1
  fi
  launch_s="$(since "$t")"
  TRY_LINE="$label: cmux Dev at $TRY_LABEL, installed and launched (sign ${sign_s} s, install ${install_s} s, launch ${launch_s} s)"
}

try_record() {
  local result="$1" total="$2" build="$3" phones="$4"
  mkdir -p "$TRY_HOME"
  /usr/bin/python3 -I - "$TRY_HOME/history.jsonl" "$result" "$total" "$build" "$phones" "$SHA" "$TRY_LABEL" "$TRY_HOW" \
    "$TRY_ROUTE" "$TRY_SDK" "$TRY_FALLBACK" <<'PY'
import json, sys, time
path, result, total, build, phones, sha, label, how, route, sdk, fallback = sys.argv[1:]
row = {"schema": "cmux.ios-try.run.v1", "at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), "result": result,
       "sha": sha, "target": label, "how": how, "route": route, "sdk": sdk, "total_s": float(total),
       "build_s": float(build), "phones": int(phones)}
if fallback:
    row["fallback"] = fallback
with open(path, "a") as f:
    f.write(json.dumps(row) + "\n")
PY
}

try_status() {
  local hist="$TRY_HOME/history.jsonl"
  [[ -f "$hist" ]] || { echo "no tries yet on this Mac ($hist)"; return 0; }
  /usr/bin/python3 -I - "$hist" <<'PY'
import json, statistics, sys
rows = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
for r in rows[-10:]:
    print(f"{r['at']}  {r['result']:4}  {r['total_s']:>6.0f} s total, {r['build_s']:>6.0f} s build  {r['target']}  ({r['how']})")
ok = [r for r in rows if r["result"] == "ok"]
# Rows from before the Linux route carry no route: a cached one says so in how, the rest came from a fleet Mac.
route = lambda r: r.get("route") or ("cache" if r["how"].startswith("cached") else "mac")
for name, sel in (("built ahead or cached", [r for r in ok if route(r) == "cache"]),
                  ("cold (Linux build)", [r for r in ok if route(r) == "linux"]),
                  ("cold (fleet Mac build)", [r for r in ok if route(r) == "mac"])):
    if sel:
        t = sorted(r["total_s"] for r in sel)
        print(f"{name}: n={len(t)} p50={statistics.median(t):.0f} s max={t[-1]:.0f} s")
PY
}

# Checks an older ahead run can leave on a head: the fleet job, and the verdict. A pull request does not start
# that workflow. Detached, the controller posts the verdict when a submitted step ends (report_check.go): success
# built, failure did not build, neutral no verdict. A tap attaches to the same step under its key.
TRY_AHEAD_CHECK="cmux Dev try build (ahead)"
TRY_FLEET_CHECK="cmux Dev try build (fleet)"

# Open pull requests into feat-cmux-next that touch the iPhone app, newest first, with each head's build state.
try_list() {
  local raw
  raw="$(gh pr list -R "$TRY_REPO" --base feat-cmux-next --state open -L "${CNX_TRY_LIST_LIMIT:-100}" \
    --json number,title,author,headRefOid,updatedAt,isDraft,files,statusCheckRollup 2>/dev/null)" ||
    { echo '{"schema":"cmux.ios-try.list.v1","error":"could not list pull requests (gh pr list; is gh signed in on this Mac?)","prs":[]}'; return 1; }
  printf '%s' "$raw" | /usr/bin/python3 -I -c "$TRY_LIST_PY" "$TRY_HOME" "$TRY_AHEAD_CHECK" "$TRY_FLEET_CHECK"
}

# stdin: gh pr list's JSON. argv: the cache folder, the verdict check's name, the fleet job's check name.
TRY_LIST_PY='
import json, os, sys
home, check, fleet = sys.argv[1], sys.argv[2], sys.argv[3]
PENDING = ("QUEUED", "IN_PROGRESS", "PENDING", "WAITING", "REQUESTED", "")
IOS = ("cmux-next-ios/", "Packages/iOS/")
rows = []
for pr in json.load(sys.stdin):
    files = [f.get("path", "") for f in pr.get("files") or []]
    runs = [c for c in pr.get("statusCheckRollup") or [] if c.get("name") == check]
    jobs = [c for c in pr.get("statusCheckRollup") or [] if c.get("name") == fleet]
    if not runs and not jobs and not any(f.startswith(IOS) for f in files):
        continue
    head = pr.get("headRefOid") or ""
    if os.path.isdir(os.path.join(home, head, "device", "CmuxMobileApp.app")):
        build = "cached"
    else:
        state = lambda c: (c.get("conclusion") or c.get("status") or "").upper()
        # Only the verdict says built: the fleet job ends green with no build when the fleet gives no verdict.
        build = {"SUCCESS": "ahead", "FAILURE": "failed", "TIMED_OUT": "failed"}.get(state(runs[-1])) if runs else None
        if build is None:
            build = "building" if any(state(c) in PENDING for c in runs[-1:] + jobs[-1:]) else "none"
    rows.append({"number": pr["number"], "title": pr.get("title", ""), "author": (pr.get("author") or {}).get("login", ""),
                 "head": head, "updated_at": pr.get("updatedAt", ""), "draft": bool(pr.get("isDraft")), "build": build})
rows.sort(key=lambda r: r["updated_at"], reverse=True)
print(json.dumps({"schema": "cmux.ios-try.list.v1", "prs": rows}, separators=(",", ":")))
'

try_main() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --device-id) REQUESTED_DEVICE_ID="${2:-}"; shift 2 ;;
      --target-worker) TARGET_WORKER="${2:-}"; shift 2 ;;
      --backend) BACKEND_ARG="${2:-}"; [[ -n "$BACKEND_ARG" ]] || try_die "--backend needs a value"; shift 2 ;;
      --sign-in) TRY_SIGN_IN=1; shift ;;
      --urgent) TRY_URGENT=1; shift ;;
      --mac-build) IPHONE_MAC_BUILD=1; shift ;;
      --sdk) IPHONE_SDK="${2:-}" IPHONE_SDK_SET=1; [[ "$IPHONE_SDK" == 26 || "$IPHONE_SDK" == 27 ]] || try_die "--sdk takes 26 or 27"; shift 2 ;;
      --dry-run) TRY_DRY_RUN=1; shift ;;
      -h|--help|help) try_usage; exit 0 ;;
      status) try_status; exit 0 ;;
      list) try_list; exit $? ;;
      -*) echo "try.sh: unknown flag $1" >&2; try_usage >&2; exit 2 ;;
      *) [[ -z "$TRY_TARGET" ]] || try_die "one target at a time (got '$TRY_TARGET' and '$1')"; TRY_TARGET="$1"; shift ;;
    esac
  done
  [[ -n "$TRY_TARGET" ]] || { try_usage >&2; try_die "name a PR, branch or commit"; }
  [[ $IPHONE_MAC_BUILD -eq 0 || $IPHONE_SDK_SET -eq 0 ]] ||
    echo "try.sh: --sdk picks the Linux build's SDK; the fleet Mac step (--mac-build) builds with its own Xcode" >&2
  SLUG=dev
  if ! xcrun --find devicectl >/dev/null 2>&1 && [[ -d /Applications/Xcode.app/Contents/Developer ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
  fi
  local t0 tb build_s
  t0="$(now_s)"
  try_resolve "$TRY_TARGET"
  review_resolve_backend
  STATE="$TRY_HOME/$SHA"
  local route_words="built on the Linux build pool with iOS SDK $IPHONE_SDK, else a fleet Mac"
  [[ "$IPHONE_MAC_BUILD" -eq 0 ]] || route_words="built on a fleet Mac (--mac-build)"
  if [[ $TRY_DRY_RUN -eq 1 ]]; then
    echo "try.sh: would put $TRY_LABEL on every connected iPhone as cmux Dev ($TRY_BUNDLE_ID), $route_words; cache $STATE"
    exit 0
  fi
  if [[ $TRY_SIGN_IN -eq 1 ]]; then
    cmux_dev_secrets_load --profile personal >/dev/null || try_die "--sign-in: the personal sign-in profile is incomplete (scripts/setup-team-dev.sh)"
    PERSONAL_EMAIL="$CMUX_UITEST_STACK_EMAIL" PERSONAL_PASSWORD="$CMUX_UITEST_STACK_PASSWORD"
    unset CMUX_UITEST_STACK_EMAIL CMUX_UITEST_STACK_PASSWORD
  fi
  mkdir -p "$STATE"
  try_lock
  local default_file
  default_file="$(dirname "$REVIEW_PHONES_FILE")/iphone-device-id"
  DEFAULT_DEVICE_ID="$(head -n 1 "$default_file" 2>/dev/null | tr -d '[:space:]' || true)"
  REVIEW_CALLER="cmux-next-ios/scripts/try.sh"
  # The phones first: no phone is reported at once, but the build still runs (built ahead for later).
  local have_phones=1
  review_resolve_phones || have_phones=0
  tb="$(now_s)"
  TRY_FAIL=""
  if ! try_get_app; then
    echo "cmux Dev: BLOCKED: $TRY_FAIL; retry: cmux-next-ios/scripts/try.sh $TRY_TARGET$(try_flags)"
    try_record fail "$(since "$t0")" "$(since "$tb")" 0
    exit 1
  fi
  build_s="$(since "$tb")"
  [[ -n "$TRY_NOTE" ]] || TRY_NOTE="$(cat "$STATE/note" 2>/dev/null || true)"
  echo "==> cmux Dev for $TRY_LABEL: $TRY_HOW, ${build_s} s"
  if [[ $have_phones -eq 0 || ${#REVIEW_TARGETS[@]} -eq 0 ]]; then
    echo "cmux Dev: built ($TRY_HOW), but BLOCKED: no connected iPhone; connect and unlock one, then rerun: cmux-next-ios/scripts/try.sh $TRY_TARGET$(try_flags)"
    try_record nophone "$(since "$t0")" "$build_s" 0
    exit 1
  fi
  local target udid label failed=0 n=0 lines=()
  for target in "${REVIEW_TARGETS[@]}"; do
    udid="${target%%$'\t'*}" label="${target#*$'\t'}"
    if try_phone "$udid" "$label"; then
      lines+=("$TRY_LINE"); n=$((n + 1))
    else
      lines+=("$label: BLOCKED: $TRY_REASON; retry: cmux-next-ios/scripts/try.sh $TRY_TARGET$(try_flags) --device-id $udid"); failed=1
    fi
  done
  local total
  total="$(since "$t0")"
  echo "==> cmux Dev: $TRY_LABEL in ${total} s (build ${build_s} s: $TRY_HOW)"
  [[ -z "$TRY_FALLBACK" ]] || echo "    fallback: $TRY_FALLBACK; built on a fleet Mac instead"
  [[ -z "$TRY_NOTE" ]] || echo "    note: $TRY_NOTE"
  [[ -z "$BACKEND_URL" ]] || echo "    backend: $BACKEND_REPORT"
  for label in "${lines[@]}"; do echo "iPhone: $label"; done
  try_record "$([[ $failed -eq 0 ]] && echo ok || echo fail)" "$total" "$build_s" "$n"
  [[ $failed -eq 0 ]]
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  try_main "$@"
fi
