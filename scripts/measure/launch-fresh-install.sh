#!/usr/bin/env bash
# Where a new copy's first launch spends its ~3 s, and which part a window can come before (Leo, 2026-11-17: "the whole
# point is a fresh launch somebody installing and launching from scratch"). On a fleet Mac's console session, one DMG:
#   cmux-ci run --class exclusive --measurement --label measure --display --key KEY \
#     --script scripts/measure/launch-fresh-install.sh --ref <sha> [--arg=dmg=nightly|URL|sha256:HEX] [--arg=reps=5] \
#     [--arg=rows=n,q,m,p,k] [--arg=trace=1] [--arg=load=N] --artifact .build/launch-fresh-install/report.tgz --timeout 5400
# dmg= is as launch-premain.sh takes it (sha256:HEX: the fleet store, a pull request's signed candidate). Rows, each
# launch the first open of a copy nothing has run, with an empty home (a person's first launch), opened through
# LaunchServices as a double-click opens it:
#   n   a new copy, not quarantined: ditto from the mounted DMG (an update's copy with no pre-warm)
#   q   the real fresh install: a DMG file quarantined as a browser download marks it, mounted, the app copied into
#       /Applications as a drag copies it (ditto, the volume's quarantine kept), opened there
#   m   the same quarantined DMG, the app opened from the mounted volume
#   p   as n, then the updater pre-warm's first step run on the copy before the open (its executable with
#       --cmux-prewarm-launch, StagedUpdatePrewarm: exec and dyld, then exit), as an installer of ours could run it
#   k   as n, then the installer package's own postinstall (scripts/cmux-next/pkg/postinstall: the exec pre-warm, the
#       CLIs and Chromium helpers, Chromium's first start, every framework file read) run on the copy as the console
#       user, as `installer -pkg` would run it after laying the copy down (RFD 0134 Table 4 row 1). No root: the
#       script's launchctl asuser, sudo -u and chown are replaced by shims that run as this user; prewarm_ms is the
#       whole postinstall, its lines are in the report (postinstall-REP.log)
#   s   as n, the executable started directly (posix_spawn, suspended) and stopped at main: spawn_ms is the kernel's
#       exec of the image (its signature and policy check), resume_to_main is dyld, the frameworks it links and
#       initializers. Splits a new copy's wait between exec and dyld with no root and no prompt.
#       On a stub that loads the framework after its main (stub_main mark), the probe splits that again at stub_main,
#       with syspolicyd's CPU in each span.
#   x   as n, but the first thing run on the new copy is the exec of a small separately signed bundle inside it (the
#       smallest Chromium helper app's executable, spawned suspended and killed): spawn_ms says whether a nested
#       bundle's first exec pays only its own check or the whole app's, which is what a small stub bundle would pay
# What the system's check costs per property of the copy, each as s (exec to main, no prompt, no LaunchServices):
#   u   as s, the copy quarantined as a browser download marks it (every file, as a quarantined DMG's copy has it)
#   t   as s, the stapled notarization ticket removed (Contents/CodeResources: outside the code signature's seal, so
#       the signature still verifies and the check must find the ticket another way)
#   v   as s, quarantined and the ticket removed (a download whose ticket is not stapled)
#       With no stapled ticket the system may ask Apple's ticket service online: every launch records network (online
#       when that service answered within 3 s just before it, else offline). This harness cannot block the network
#       (that needs root beyond the fleet's sudo), so an offline arm needs a host with no route out.
#   r   as s, then the same copy exec'd again: the row is the second launch (first_main_start is the first's), which
#       says whether the check is paid once per copy
# Each launch also records the copy's size (app_kb), file count (app_files), Mach-O count (app_macho) and whether a
# stapled ticket was there (ticket), so a run on two builds can put a cost on bundle bytes and files.
# Every launch gets a new DMG file (q, m) or a new copy (n) and a new quarantine event, so no row reuses a check.
# Per launch, ms from the open request: the system's "downloaded from the Internet" prompt on screen and gone (its Open
# pressed by the console's CuaDriver at once, so a person's reading time is not in the row), the process start, `main`
# (the app's main_start mark: the framework's code on a stub build), the first window on screen, and usable (the
# window_usable mark: Home's field has the keys). And the CPU syspolicyd, XprotectService, amfid and trustd spent
# across it, whether the app ran translocated, and the copy's quarantine attribute before and after.
# trace=1 adds one traced launch per row, not in the medians: fs_usage (root) across it and the system log of the
# checkers, reduced to LF-TRACE: when the app's process made its first file call (dyld's first look: everything
# before it is before the executable's first instruction), when it opened CmuxNextApp.framework and Chromium's
# framework, and the checkers' first and last read of the copy's files.
# Prints LF-LAYOUT once (the build's layout; layout.txt in the report has the ls, otool -L and codesign -dv it rests
# on), LF-RUN per launch, LF-TABLE per row, LF-TRACE per traced launch. The report keeps the measured app's
# Info.plist for its CFBundleVersion and CMUXCommit after the copies and DMG have been deleted.
# With row q or m it declares the Gatekeeper prompts it raises to the fleet's dialog alarm (a marker in
# /Users/Shared/cmux-build-fleet/expected-dialogs, removed on exit) and answers each itself: Open for the measured open, Cancel for one still up after a launch or at exit (LF-PROMPT lines). It never presses
# anything on a keychain or password panel; each launch's home gets its own login keychain so none comes up.
set -uo pipefail

LF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# load=N (duress): N busy-loop processes run across every launch (no load wait; each row carries its load1), for the
# same rows on a busy Mac. 0, the default, measures an idle one.
# store_fetch, gate, checker_cpu, load1, wait_load from the pre-main study's harness (its main does not run).
source "$LF_DIR/launch-premain.sh"

main() {
  cd "$LF_DIR/../.." || exit 3
  local out="$PWD/.build/launch-fresh-install" dmg=nightly reps=5 rows="n,q,m,p" trace=0 load=0 arg rc=0 rep row
  rm -rf "$out" && mkdir -p "$out" && chmod 0777 "$out"
  for arg in "$@"; do
    case "$arg" in
      dmg=nightly|dmg=https://*|dmg=sha256:*) dmg="${arg#dmg=}" ;;
      reps=*) reps="${arg#reps=}" ;;
      rows=*) rows="${arg#rows=}" ;;
      trace=0|trace=1) trace="${arg#trace=}" ;;
      load=*) load="${arg#load=}" ;;
      *) echo "unknown argument: $arg" >&2; exit 2 ;;
    esac
  done
  [[ "$reps" =~ ^([1-9]|1[0-2])$ ]] || { echo "reps= must be 1 to 12" >&2; exit 2; }
  [[ "$rows" =~ ^[nqmpksxtuvr](,[nqmpksxtuvr])*$ ]] || { echo "rows= takes n,q,m,p,k,s,x,t,u,v,r" >&2; exit 2; }
  [[ "$load" =~ ^([0-9]|[12][0-9]|3[0-2])$ ]] || { echo "load= must be 0 to 32" >&2; exit 2; }
  echo "LF host $(hostname -s) chip=\"$(sysctl -n machdep.cpu.brand_string)\" macOS $(sw_vers -productVersion) session $(launchctl managername)"
  can_trace && echo "LF root yes" || echo "LF root no (trace=1 needs sudo for /usr/bin/fs_usage)"
  xcrun swiftc -O -o "$out/launch-premain" scripts/measure/launch-premain.swift >"$out/swiftc.log" 2>&1 \
    || { echo "LF probe build failed"; cat "$out/swiftc.log"; exit 3; }
  if [[ "$dmg" == nightly ]]; then
    dmg="$(curl -fsSL --proto '=https' --retry 3 --retry-all-errors -H "Cache-Control: no-cache" https://files-next.cmux.com/nightly-next/appcast-arm64.xml \
      | grep -oE 'url="https://[^"]+-macos-arm64-[0-9]+\.dmg"' | head -1 | cut -d'"' -f2)"
  fi
  if [[ "$dmg" == sha256:* ]]; then
    [[ "$dmg" =~ ^sha256:[0-9a-f]{64}$ ]] || { echo "dmg=sha256: takes 64 lowercase hex" >&2; exit 2; }
    echo "LF dmg $dmg"
    store_fetch "${dmg#sha256:}" "$out/app.dmg" || { echo "LF download failed"; exit 3; }
  else
    [[ "$dmg" == https://* ]] || { echo "LF no nightly DMG in the feed"; exit 3; }
    echo "LF dmg $dmg"
    curl -fsSL --proto '=https' --retry 3 --retry-all-errors -A cmux-launch-fresh-install/1 -o "$out/app.dmg" "$dmg" || { echo "LF download failed"; exit 3; }
  fi
  gate dmg open "$out/app.dmg"
  source scripts/ci/lib/signing-runtime-guard.sh
  cmux_signing_runtime_guard || exit 3
  # The build's layout (bundle_layout: stub executable and CmuxNextApp.framework or not), from the DMG's own app.
  mkdir -p "$out/mnt-layout"
  if hdiutil attach "$out/app.dmg" -nobrowse -readonly -noautofsck -mountpoint "$out/mnt-layout" >/dev/null; then
    bundle_layout "$(find "$out/mnt-layout" -maxdepth 1 -name '*.app' | head -1)" "$out/layout.txt" LF
    hdiutil detach "$out/mnt-layout" >/dev/null || hdiutil detach -force "$out/mnt-layout" >/dev/null
  else
    echo "LF-LAYOUT unknown: attach failed"
  fi
  OUT="$out"
  cua_pick "$out"
  [[ -x "$CUA" ]] && echo "LF cua $(console "$CUA" permissions status 2>&1 | tr '\n' ' ' | head -c 200)" || echo "LF cua none: a prompt cannot be pressed"
  # Where q drags the app: /Applications when the console user may write it, as on a person's Mac; else ~/Applications.
  APPS=/Applications
  console /bin/test -w /Applications || APPS="$(console /bin/sh -c 'mkdir -p "$HOME/Applications" && echo "$HOME/Applications"')"
  echo "LF applications $APPS"
  RUN_ID="lf$$-$(date +%s)"
  local list; IFS=, read -r -a list < <(printf '%s\n' "$rows")
  # The prompts on screen before the first row are not this job's: no sweep presses them.
  PROMPT_BASELINE="$(prompts ids 2>/dev/null)"
  # Rows q and m raise Gatekeeper's prompt on purpose: say so to the fleet's dialog alarm for this run, and take the
  # word back on every exit, after a last sweep of any prompt the job left.
  LOAD_PIDS=""
  # shellcheck disable=SC2086 # LOAD_PIDS is a space-separated pid list.
  trap 'sweep_prompts Cancel exit; marker_remove; [[ -n "$LOAD_PIDS" ]] && kill $LOAD_PIDS 2>/dev/null' EXIT
  trap 'exit 129' HUP; trap 'exit 130' INT; trap 'exit 143' TERM
  [[ ",$rows," == *,q,* || ",$rows," == *,m,* ]] && marker_write
  if [[ "$load" -gt 0 ]]; then
    local j; for ((j = 0; j < load; j++)); do (while :; do :; done) & LOAD_PIDS="$LOAD_PIDS $!"; done
    wait_load() { :; }
    sleep 5
    echo "LF load $load busy loops, load1 $(load1)"
  fi
  if [[ "$trace" == 1 ]]; then
    for row in "${list[@]}"; do wait_load "$row" T; first "$row" T || rc=1; done
  fi
  for ((rep = 1; rep <= reps; rep++)); do
    local n=${#list[@]} k
    for ((k = 0; k < n; k++)); do
      row="${list[$(((k + rep - 1) % n))]}"
      wait_load "$row" "$rep"
      first "$row" "$rep" || rc=1
    done
  done
  python3 -I - "$out/runs.jsonl" <<'PY'
import json, statistics, sys
rows = [json.loads(line) for line in open(sys.argv[1]) if line.strip()]
def med(vals):
    vals = [v for v in vals if isinstance(v, (int, float))]
    return {"median": round(statistics.median(vals), 1), "min": min(vals), "max": max(vals), "n": len(vals)} if vals else None
for name in dict.fromkeys(r["row"] for r in rows):
    runs = [r for r in rows if r["row"] == name and r.get("rep") != "T" and r.get("mode") in ("first", "exec", "spawn")]
    table = {"row": name, "n": len(runs), "errors": sum(1 for r in runs if r.get("error")),
             "translocated": sum(1 for r in runs if r.get("translocated")),
             "prompted": sum(1 for r in runs if isinstance(r.get("prompt"), (int, float))),
             # Launches that started with an unanswered prompt of an earlier launch on screen, and that left one.
             "prompts_before": sum(1 for r in runs if r.get("prompts_before")),
             "prompt_left": sum(1 for r in runs if r.get("prompt_left")),
             "online": sum(1 for r in runs if r.get("network") == "online")}
    for key in ("prompt", "prompt_gone", "start", "main", "window", "usable", "main_start",
                "syspolicyd_ms", "xprotect_ms", "amfid_ms", "trustd_ms", "mount_ms", "prepare_checker_ms", "prewarm_ms",
                "spawn_ms", "resume_to_main", "request_to_start", "stub_main", "resume_to_stub_main", "stub_main_to_main",
                "syspolicyd_to_stub_main", "syspolicyd_stub_to_main", "syspolicyd_to_main", "first_main_start",
                "app_kb", "app_files", "app_macho"):
        table[key] = med([r.get(key) for r in runs])
    # The prompt's dwell (on screen to dismissed) is a person's click, not ours to cut: window, usable and main are
    # reported as measured above and again with the dwell subtracted (*_less_dwell; equal to the measured value when
    # no prompt showed). window_after_prompt is the window's time after the prompt was gone.
    num = lambda v: isinstance(v, (int, float))
    def dwell(r):
        return r["prompt_gone"] - r["prompt"] if num(r.get("prompt")) and num(r.get("prompt_gone")) else 0
    table["dwell"] = med([dwell(r) for r in runs if num(r.get("prompt")) and num(r.get("prompt_gone"))])
    for key in ("main", "window", "usable"):
        table[key + "_less_dwell"] = med([r[key] - (dwell(r) if num(r.get("prompt")) and r["prompt"] < r[key] else 0)
                                          for r in runs if num(r.get(key))])
    table["window_after_prompt"] = med([r["window"] - r["prompt_gone"] for r in runs
                                        if num(r.get("window")) and num(r.get("prompt_gone"))])
    print("LF-TABLE", json.dumps(table), flush=True)
PY
  tar -czf "$out.tgz" -C "$out" --exclude '*.dmg' --exclude 'copy-*' --exclude 'mnt-*' --exclude 'home-*' . 2>/dev/null && mv "$out.tgz" "$out/report.tgz"
  exit "$rc"
}

# console CMD...: launch-premain.sh's (sourced above), as is fresh_keychain.

# The fleet's dialog alarm (cmuxterm-hq, "expected dialogs") pages for every system prompt on a fleet Mac's screen
# unless a live job declared it: one marker per run, <owner>-<pid>.json, written atomically, its expiry at most 2 h
# away (the reader ignores a marker with a dead pid, a past expiry, or an expiry over 2 h after its mtime). Only
# "gatekeeper": a keychain or password panel (SecurityAgent, coreautha) always pages, whatever a marker says.
EXPECTED_DIALOGS_DIR="${LF_EXPECTED_DIALOGS_DIR:-/Users/Shared/cmux-build-fleet/expected-dialogs}"
# The job's own bound: the cmux-ci --timeout the header gives (5400 s), at most 2 h.
MARKER_BOUND_S="${LF_MARKER_BOUND_S:-5400}"
((MARKER_BOUND_S > 7200)) && MARKER_BOUND_S=7200
MARKER="" MARKER_EXPIRES=0

# marker_write: this run's marker, expiring now + the bound (a run that outlives it rewrites it: marker_refresh).
marker_write() {
  local file="$EXPECTED_DIALOGS_DIR/launch-fresh-install-$$.json" tmp expires
  if [[ ! -d "$EXPECTED_DIALOGS_DIR" ]]; then
    mkdir -p "$EXPECTED_DIALOGS_DIR" 2>/dev/null && chmod 1777 "$EXPECTED_DIALOGS_DIR" 2>/dev/null \
      || { echo "LF expected-dialogs: cannot make $EXPECTED_DIALOGS_DIR; the alarm will page for this run's prompts"; return 0; }
  fi
  expires=$(($(date +%s) + MARKER_BOUND_S))
  tmp="$(mktemp "$EXPECTED_DIALOGS_DIR/.launch-fresh-install-$$.tmp.XXXXXX")" \
    || { echo "LF expected-dialogs: cannot write in $EXPECTED_DIALOGS_DIR"; return 0; }
  if python3 -I -c '
import datetime, json, sys
expires = datetime.datetime.fromtimestamp(int(sys.argv[2]), datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
print(json.dumps({"schema": "expected-dialogs/v1", "kinds": ["gatekeeper"], "owner": "launch-fresh-install",
                  "pid": int(sys.argv[1]), "expires": expires}))' "$$" "$expires" >"$tmp" \
      && chmod 0644 "$tmp" && mv -f "$tmp" "$file"; then
    MARKER="$file" MARKER_EXPIRES=$expires
    echo "LF expected-dialogs $file expires $expires"
  else
    rm -f "$tmp"; echo "LF expected-dialogs: marker not written"
  fi
}

# marker_refresh: rewrite the marker when less than 15 min of it is left (a long run, many reps).
marker_refresh() { [[ -n "$MARKER" ]] && (($(date +%s) + 900 > MARKER_EXPIRES)) && marker_write; return 0; }

marker_remove() { [[ -n "$MARKER" ]] && rm -f "$MARKER"; MARKER=""; }

# cua_pick DIR: CUA, the console's CuaDriver as a shim in DIR that reaches its daemon. cua-driver finds the daemon's
# socket under $HOME/Library/Caches/cua-driver, and a fleet step's HOME is the step's own home, so every press there
# failed with "Cua Driver daemon is not running" (cmux21, rows q and m, 2026-11-22). The shim runs it with the HOME
# whose socket exists: this HOME, this user's own home, or the console user's.
cua_pick() {
  local real=/Applications/CuaDriver.app/Contents/MacOS/cua-driver home="" h u
  CUA="$real"
  [[ -x "$real" ]] || return 0
  for u in "" "$(id -un)" "$(stat -f %Su /dev/console 2>/dev/null)"; do
    if [[ -z "$u" ]]; then h="$HOME"; else h="$(dscl . -read "/Users/$u" NFSHomeDirectory 2>/dev/null | awk '{print $2}')"; fi
    [[ -n "$h" && -S "$h/Library/Caches/cua-driver/cua-driver.sock" ]] && { home="$h"; break; }
  done
  [[ -n "$home" ]] || { echo "cua: no daemon socket under $HOME or the console user's home; CuaDriver calls may fail" >&2; return 0; }
  mkdir -p "$1" && printf '#!/bin/sh\nHOME=%q exec %q "$@"\n' "$home" "$real" >"$1/cua-driver" && chmod +x "$1/cua-driver" \
    && CUA="$1/cua-driver"
}

# prompts ARGS...: launch-fresh-install-prompts.py in the console session, with the console's CuaDriver.
prompts() {
  [[ -x "${CUA:-}" ]] || return 1
  console /usr/bin/python3 -I "$LF_DIR/launch-fresh-install-prompts.py" "$CUA" "$@"
}

# sweep_prompts Open|Cancel WHEN: press the button on each "downloaded from the Internet" prompt this job raised (none
# from before it), and name any keychain or password panel on screen (never pressed): LF-PROMPT lines.
sweep_prompts() { prompts press "$1" "${PROMPT_BASELINE:-}" "$2" 2>>"${OUT:-/tmp}/prompts.log"; return 0; }

# quarantine FILE: a quarantine attribute as a browser's download writes it (flags 0083, now, the agent, a new event).
quarantine() {
  xattr -w com.apple.quarantine "0083;$(printf '%x' "$(date +%s)");Safari;$(uuidgen)" "$1"
}

# A fleet host's sudoers is scoped to named commands: ask for fs_usage itself (sudo -n true is not on every list).
can_trace() { sudo -n -l /usr/bin/fs_usage >/dev/null 2>&1; }

qattr() { xattr -p com.apple.quarantine "$1" 2>/dev/null || echo none; }

# cpu_delta BEFORE AFTER: the checkers' summed CPU ms between two checker_cpu readings.
cpu_delta() {
  awk -v b="$1" -v a="$2" 'BEGIN { n = split(b, x, " "); split(a, y, " "); t = 0
    for (i = 1; i <= n; i++) { split(x[i], p, "="); split(y[i], q, "="); t += q[2] - p[2] }; print t }'
}

now_ms() { python3 -I -c 'import time; print(int(time.time() * 1000))'; }

# first ROW REP: one copy made as ROW makes it, its first open measured, then the copy and its DMG deleted.
first() {
  local name="$1" rep="$2" tag="$1-$2" mount app dmgfile copied_by=none dir before after line rc=0
  mount="$OUT/mnt-$tag" dmgfile="$OUT/$tag.dmg"
  mkdir -p "$mount" "$OUT/home-$tag" && chmod 0777 "$OUT/home-$tag"
  cp "$OUT/app.dmg" "$dmgfile" || return 1
  local mounted_by=hdiutil mount_ms=null prewarm_ms=null cpu_prepare
  cpu_prepare="$(checker_cpu)"
  # Every row mounts with hdiutil, unbrowsed, at the job's own mount point. Rows q and m quarantine the DMG file first;
  # hdiutil carries that onto the volume's files, so the copy (q) and the mounted app (m) are quarantined as a
  # download's are. -noautofsck: hdiutil checks a quarantined image with fsck_apfs before mounting it, and fsck_apfs
  # reading the image's device asks "would like to access files on a removable volume" in the worker's name
  # (cmux-austin-mini-0, 2026-11-19 10:53Z, tccd: accessing fsck_apfs, responsible the worker). Never `open DMG`: DiskImageMounter mounts it under /Volumes, where a walk of the job (or of anything
  # else on the Mac) asks "would like to access files on a removable volume" in the worker's name, and it stayed mounted
  # after the run (cmux-austin-mini-0, 2026-11-19, job c5408b53).
  if [[ "$name" == q || "$name" == m ]]; then
    quarantine "$dmgfile"
    marker_refresh
  fi
  hdiutil attach "$dmgfile" -nobrowse -readonly -noautofsck -mountpoint "$mount" >/dev/null || { echo "LF attach failed $tag"; return 1; }
  local found; found="$(find "$mount" -maxdepth 1 -name '*.app' | head -1)"
  case "$name" in
    n|p|k|s|x|t|u|v|r) dir="$OUT/copy-$tag"; mkdir -p "$dir"; ditto "$found" "$dir/$(basename "$found")" && copied_by=ditto
       app="$dir/$(basename "$found")" ;;
    q) dir="$APPS/cmux-fresh-install-$RUN_ID-$tag"
       console /bin/mkdir -p "$dir"
       # ditto keeps the volume's quarantine, as a drag's copy does. Never Finder's copy through osascript: an Apple
       # event to Finder asks "wants access to control Finder" on a screen nobody answers (cmux-austin-mini-0,
       # 2026-11-19), and the row fell back to ditto anyway.
       console /usr/bin/ditto "$found" "$dir/$(basename "$found")" && copied_by=ditto
       app="$dir/$(basename "$found")" ;;
    m) app="$found"; copied_by=mounted ;;
  esac
  [[ "$name" != m ]] && { hdiutil detach "$mount" >/dev/null || hdiutil detach -force "$mount" >/dev/null; }
  if [[ "$name" == p ]]; then
    local exe t_warm
    exe="$app/Contents/MacOS/$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$app/Contents/Info.plist")"
    t_warm="$(now_ms)"
    console /usr/bin/perl -e 'alarm 60; exec @ARGV' "$exe" --cmux-prewarm-launch >/dev/null 2>&1
    prewarm_ms=$(($(now_ms) - t_warm))
  elif [[ "$name" == k ]]; then
    local t_warm
    t_warm="$(now_ms)"
    pkg_postinstall "$app" "$tag" >"$OUT/postinstall-$tag.log" 2>&1
    prewarm_ms=$(($(now_ms) - t_warm))
  fi
  # The copy's properties the check may cost by, then the row's change to them (t, v: no stapled ticket; u, v:
  # quarantined like a download's copy, every file).
  local ticket=absent app_kb app_files app_macho
  [[ -f "$app/Contents/CodeResources" ]] && ticket=present
  if [[ "$name" == t || "$name" == v ]] && [[ "$ticket" == present ]]; then
    rm -f "$app/Contents/CodeResources" && ticket=removed
  fi
  [[ "$name" == u || "$name" == v ]] && xattr -r -w com.apple.quarantine "0083;$(printf '%x' "$(date +%s)");Safari;$(uuidgen)" "$app"
  local network=offline
  curl -s -o /dev/null -m 3 https://api.apple-cloudkit.com/ && network=online
  app_kb="$(du -sk "$app" | cut -f1)"
  app_files="$(find "$app" -type f | wc -l | tr -d ' ')"
  app_macho="$(find "$app" -type f -perm -u+x -print0 | xargs -0 file -b 2>/dev/null | grep -c 'Mach-O')"
  # What the checkers spent while the DMG was mounted and the copy made (and pre-warmed, row p): before the open.
  local prepare_checker_ms; prepare_checker_ms="$(cpu_delta "$cpu_prepare" "$(checker_cpu)")"
  before="$(qattr "$app")"
  local fw="$app/Contents/Frameworks/CmuxNextApp.framework/CmuxNextApp" fwq
  fwq="$(qattr "$fw")"
  local cpu_before trace_pid="" t0 first_main=null
  cpu_before="$(checker_cpu)"
  if [[ "$rep" == T ]] && can_trace; then
    # fs_usage itself under sudo (a fleet host's sudoers allows /usr/bin/fs_usage, not a shell); the redirect stays in
    # this unprivileged shell. -t 70 ends it after the launch's 60 s bound; the plain kill below ends it sooner (sudo
    # runs with this user's real uid, so it takes the signal and passes it to fs_usage).
    # shellcheck disable=SC2024
    sudo -n /usr/bin/fs_usage -w -t 70 -f filesys -f exec >"$OUT/fs-$tag.txt" 2>&1 &
    trace_pid=$!
    # Until fs_usage is tracing: its first event is in the file (the system always has file activity), 10 s.
    for _ in $(seq 100); do
      [[ -s "$OUT/fs-$tag.txt" ]] && break
      kill -0 "$trace_pid" 2>/dev/null || break
      sleep 0.1
    done
    [[ -s "$OUT/fs-$tag.txt" ]] || echo "LF-WARN fs_usage logged nothing within 10 s for $tag" >&2
  fi
  # The probe makes $OUT/home-$tag/h the app's HOME (launch-premain.swift environment).
  fresh_keychain "$OUT/home-$tag/h"
  t0="$(date '+%Y-%m-%d %H:%M:%S')"
  if [[ "$name" == x ]]; then
    local helper
    # Anywhere under Frameworks (the stub layout nests them in a framework), each by its own CFBundleExecutable.
    helper="$(find "$app/Contents/Frameworks" -maxdepth 6 -type d -name '* Helper*.app' -prune | while read -r h; do
      plist="$h/Contents/Info.plist" bin=""
      [[ -f "$plist" ]] && bin="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$plist" 2>/dev/null || true)"
      e="$h/Contents/MacOS/${bin:-$(basename "$h" .app)}"
      [[ -f "$e" && -x "$e" ]] && echo "$(stat -f %z "$e") $e"; done | sort -n | head -1 | cut -d' ' -f2-)"
    [[ -n "$helper" ]] || echo "LF x: no nested Helper app under $app/Contents/Frameworks" >&2
    line="$(console "$OUT/launch-premain" spawn "$helper" "$tag" 2>>"$OUT/probe.log" | grep '^LP-RUN ')" || rc=1
  elif [[ "$name" =~ ^[stuvr]$ ]]; then
    # The hold file exists before the spawn: the probe resumes the suspended child as soon as it has its pid.
    touch "$OUT/hold-$tag" && chmod 0666 "$OUT/hold-$tag"
    if [[ "$name" == r ]]; then
      # The copy's first launch, not the row's: only its main_start is kept.
      local first_line
      first_line="$(console "$OUT/launch-premain" exec "$app" "$OUT/home-$tag" "$tag-1" "$OUT/hold-$tag" 2>>"$OUT/probe.log" | grep '^LP-RUN ')"
      first_main="$(printf '%s' "${first_line#LP-RUN }" | python3 -I -c 'import json,sys
try: print(json.dumps(json.load(sys.stdin).get("main_start")))
except ValueError: print("null")')"
      sleep 1
    fi
    line="$(console "$OUT/launch-premain" exec "$app" "$OUT/home-$tag" "$tag" "$OUT/hold-$tag" 2>>"$OUT/probe.log" | grep '^LP-RUN ')" || rc=1
    rm -f "$OUT/hold-$tag"
  else
    line="$(console /usr/bin/env LF_CUA="$CUA" "$OUT/launch-premain" first "$app" "$OUT/home-$tag" "$tag" 3 2>>"$OUT/probe.log" | grep '^LP-RUN ')" || rc=1
  fi
  local cpu_after; cpu_after="$(checker_cpu)"
  after="$(qattr "$app")"
  [[ -n "$trace_pid" ]] && { kill -INT "$trace_pid" 2>/dev/null; wait "$trace_pid" 2>/dev/null; }
  [[ "$rep" == T ]] && log show --start "$t0" --style compact \
    --predicate 'process == "syspolicyd" OR process == "XprotectService" OR process == "amfid" OR sender == "AppleSystemPolicy" OR sender == "AppleMobileFileIntegrity"' \
    >"$OUT/log-$tag.txt" 2>&1
  [[ -z "$line" ]] && line='LP-RUN {"error": "no result"}'
  local json
  json="$(echo "${line#LP-RUN }" | python3 -I -c '
import json, sys
r = json.load(sys.stdin)
b = dict(p.split("=") for p in sys.argv[4].split()); a = dict(p.split("=") for p in sys.argv[5].split())
for k in b: r[k + "_ms"] = int(a[k]) - int(b[k])
r.update(row=sys.argv[1], rep=sys.argv[2] if sys.argv[2] == "T" else int(sys.argv[2]), copied_by=sys.argv[3],
         quarantine_before=sys.argv[6], quarantine_after=sys.argv[7], framework_quarantine=sys.argv[8], load=float(sys.argv[9]),
         mounted_by=sys.argv[10], mount_ms=json.loads(sys.argv[11]), prewarm_ms=json.loads(sys.argv[12]),
         prepare_checker_ms=int(sys.argv[13]), ticket=sys.argv[14], app_kb=int(sys.argv[15]), app_files=int(sys.argv[16]),
         app_macho=int(sys.argv[17]), first_main_start=json.loads(sys.argv[18]), network=sys.argv[19])
print(json.dumps(r, sort_keys=True))' "$name" "$rep" "$copied_by" "$cpu_before" "$cpu_after" "$before" "$after" "$fwq" "$(load1)" \
    "$mounted_by" "$mount_ms" "$prewarm_ms" "$prepare_checker_ms" "$ticket" "$app_kb" "$app_files" "$app_macho" "$first_main" "$network")"
  echo "LF-RUN $json"
  # Every process this copy left (the app, its helpers, the daemons a quit keeps), from the copy or where it ran
  # translocated.
  local ran pids
  ran="$(printf '%s' "$json" | python3 -I -c 'import json,sys; print(json.load(sys.stdin).get("ran_from") or "")')"
  pids="$(ps -axo pid=,command= | LF_A="$app/" LF_B="${ran:-$app}/" awk 'index($0, ENVIRON["LF_A"]) || index($0, ENVIRON["LF_B"]) { print $1 }')"
  [[ -n "$pids" ]] && { sudo -n kill $pids 2>/dev/null || kill $pids 2>/dev/null; }
  # Until those processes have exited (ps, not kill -0: some run as root), 10 s.
  if [[ -n "$pids" ]]; then
    for _ in $(seq 100); do
      ps -p "$(echo $pids | tr ' ' ',')" >/dev/null 2>&1 || break
      sleep 0.1
    done
    ps -p "$(echo $pids | tr ' ' ',')" >/dev/null 2>&1 && echo "LF-WARN processes of $tag still up 10 s after the signal: $(echo $pids)" >&2
  fi
  # The measured open is over: a prompt still up (a press that missed, one a copy's helper raised) is not needed.
  # Cancel it now, while its copy exists; with the copy deleted under it, it stays as '"(null)" is an app downloaded
  # from the Internet'.
  [[ "$name" == q || "$name" == m ]] && sweep_prompts Cancel "after $tag"
  echo "$json" >>"$OUT/runs.jsonl"
  [[ "$rep" == T ]] && trace_row "$tag" "$app" "$json"
  # Capture the build identity after timing, while the measured copy still exists.
  if [[ ! -f "$OUT/Info.plist" ]]; then
    cp "$app/Contents/Info.plist" "$OUT/Info.plist" || rc=1
  fi
  # Only what this launch made: the copy (or the mount) and its DMG file.
  case "$name" in
    n|p|k|s|x|t|u|v|r) rm -rf "$OUT/copy-$tag" "$OUT/pkgscripts-$tag" ;;
    q) console /bin/rm -rf "$dir" ;;
    m) hdiutil detach "$mount" >/dev/null 2>&1 || hdiutil detach -force "$mount" >/dev/null 2>&1 ;;
  esac
  rm -f "$dmgfile"
  rm -rf "$OUT/home-$tag"
  [[ "$json" != *'"error"'* ]] && return "$rc"
  return 1
}

# pkg_postinstall APP TAG: the installer package's postinstall run on APP as `installer -pkg` runs it (its folder, the
# boot volume), with the pkg.env build-pkg.sh writes beside it, as the console user. Shims stand in for root's steps:
# launchctl asuser UID CMD and sudo -u USER -H CMD run CMD as this user, chown does nothing (the copy is already this
# user's, as the postinstall's chown leaves it).
pkg_postinstall() {
  local app="$1" tag="$2" d="$OUT/pkgscripts-$2" plist="$1/Contents/Info.plist" pb="${LF_PLISTBUDDY:-/usr/libexec/PlistBuddy}"
  mkdir -p "$d/shim"
  cp "$LF_DIR/../cmux-next/pkg/postinstall" "$d/postinstall" && chmod 0755 "$d/postinstall" || return 1
  printf 'APP_NAME=%q\nEXECUTABLE=%q\nBUNDLE_ID=%q\nBUILD=%q\n' "$(basename "$app")" \
    "$("$pb" -c 'Print :CFBundleExecutable' "$plist")" \
    "$("$pb" -c 'Print :CFBundleIdentifier' "$plist")" "$("$pb" -c 'Print :CFBundleVersion' "$plist")" >"$d/pkg.env"
  # shellcheck disable=SC2016 # the shims' own "$@", expanded when they run
  printf '#!/bin/sh\nshift 2\nexec "$@"\n' >"$d/shim/launchctl"
  printf '#!/bin/sh\nwhile [ "$#" -gt 0 ]; do case "$1" in -u) shift 2 ;; -H) shift ;; *) break ;; esac; done\nexec "$@"\n' >"$d/shim/sudo"
  printf '#!/bin/sh\nexit 0\n' >"$d/shim/chown"
  chmod 0755 "$d/shim/"*
  # The probe's HOME for this launch, so the postinstall's launch marker lands where the measured open reads it.
  # Through console as every step here (the env rides inside it: the console session starts clean).
  console /usr/bin/env HOME="$OUT/home-$tag/h" CFFIXED_USER_HOME="$OUT/home-$tag/h" CMUX_PKG_CONSOLE_USER="$(id -un)" \
    CMUX_PKG_LAUNCHCTL="$d/shim/launchctl" CMUX_PKG_SUDO="$d/shim/sudo" CMUX_PKG_CHOWN="$d/shim/chown" \
    /bin/bash "$d/postinstall" "$OUT/pkg-$tag.pkg" "$(dirname "$app")" /
}

# trace_row TAG APP RUNJSON: fs-TAG.txt and log-TAG.txt reduced to one LF-TRACE row (launch-fresh-install-trace.py).
trace_row() {
  python3 -I "$LF_DIR/launch-fresh-install-trace.py" "$OUT/fs-$1.txt" "$OUT/log-$1.txt" "$2" "$3"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
