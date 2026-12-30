#!/usr/bin/env bash
# Persona dogfood walk (cmuxterm-hq docs/dogfood/personas): a fresh NEXT NIGHTLY on a fleet Mac, driven the way a
# person would, with timings and screenshots returned as one artifact.
#
#   cmux-ci run --class exclusive --display --measurement --pin-strict --label measure --label cua-driver-granted --script scripts/measure/persona-walk.sh \
#     --ref SHA --target-worker HOST --artifact artifacts/persona-walk/report.tgz --arg=mode=probe
#   (SHA on feat-cmux-next or main; the job needs an open PR for the branch it runs from.)
#
# mode=probe   what the step can see: user, console session, displays, cmux CLI, Computer Use readiness.
# mode=p0           P0 task 1: download the newest NIGHTLY, install a scratch copy, launch it, time to first window,
#                   type a first message and read what the app answered.
# mode=p0-casual    p0, then P0's first tasks the way a terminal person does them: a shell in a new tab, more tabs, a
#                   split, switching by keyboard, a 2,000-line paste, Find, Settings.
# mode=p0-hardcore  p0-casual, then a million lines of output, 20 tabs, and quit and reopen (tabs come back).
# mode=p1           P1 (2024: one chat, chats by hand): p0's install and first window, then a chat beside the terminal,
#                   an error pasted into it, a second chat started by hand, the first found again (Search Agent Chats),
#                   and a file attached. Signed out by default (signin=route signs the chats).
# mode=p1-casual    p1, then p0-casual's terminal tasks (the 2024 person still lives in the terminal).
# mode=p2           p0, then P2 (2025): claude in two worktree tabs, a background tab's ask, the needs-you mark and its
#                   click (scripts/measure/persona-walk-p2.sh).
# signin=none       (default) every step signed out, as a person bringing nothing.
# signin=route      the chat steps reach a signed agent: p0's first message still goes out signed out (that finding
#                   stays), then the app quits and relaunches with ANTHROPIC_BASE_URL at the signing route and the
#                   placeholder key (the route signs; no credential reaches the host), as chief-latency.sh does.
#                   base_url=URL picks the route (default the SR2 router).
# The gallery is artifacts/persona-walk/report.tgz: pass --artifact artifacts/persona-walk/report.tgz or it is lost.
# New terminals open with Ctrl-` (Cmd-T opens a chat); Cmd-Q asks once, so quit presses it twice.
# Each task is judged by its effect, not by the keys sent: the command typed writes a marker file, and a task whose
# marker never appears is a STUCK line (a person would have been stuck there too).
set -uo pipefail
_cmux_measure_dmg_cache="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/scripts/measure/nightly-dmg-cache.sh"
if [[ -f "$_cmux_measure_dmg_cache" ]]; then
  # shellcheck source=scripts/measure/nightly-dmg-cache.sh
  . "$_cmux_measure_dmg_cache"
else
  measure_download_nightly_dmg() { curl -fsSL --proto "=https" --retry 3 --retry-all-errors -A "${3:-cmux-measure/1}" -o "$2" "$1"; }
fi
cd "$(git rev-parse --show-toplevel)"

mode=probe
appcast=https://files-next.cmux.com/nightly-next/appcast-arm64.xml
signin=none
base_url=http://100.120.48.119:4016
for a in "$@"; do
  case "$a" in
    mode=*) mode=${a#mode=} ;;
    appcast=*) appcast=${a#appcast=} ;;
    signin=*) signin=${a#signin=} ;;
    base_url=*) base_url=${a#base_url=} ;;
    *) echo "unknown arg: $a" >&2; exit 2 ;;
  esac
done

case "$signin" in none|route) ;; *) echo "signin= is none or route, not $signin" >&2; exit 2 ;; esac
[[ "$base_url" =~ ^https?://[A-Za-z0-9.-]+(:[0-9]{1,5})?$ ]] || { echo "base_url must be http(s)://host[:port]" >&2; exit 2; }
# The env a launch adds: empty until the walk switches to the signed route (route_on).
route_env=()

out=artifacts/persona-walk
mkdir -p "$out/shots"
work=$(mktemp -d /tmp/persona-walk.XXXXXX)
log="$out/log.txt"
: >"$log"
note() { printf '%s %s\n' "$(date -u +%H:%M:%S)" "$*" | tee -a "$log"; }
now_ms() { python3 -c 'import time;print(int(time.time()*1000))'; }
# macOS has no timeout(1): perl's alarm bounds a command the same way.
to() { local s=$1; shift; perl -e '$t=shift; defined($p=fork) or die qq(fork $!); if(!$p){setpgrp; exec @ARGV or die qq(exec $ARGV[0]: $!)} $SIG{$_}=sub{kill KILL=>-$p,$p; exit 142} for qw(ALRM INT TERM HUP); alarm $t; waitpid $p,0; exit($?&127 ? 128+($?&127) : $?>>8)' "$s" "$@"; }
# The cmux CLI on a fleet PATH is a dev shim; use the CLI inside an app bundle.
app_cli() { local c; for c in "$1/Contents/Resources/bin/cmux" "$1/Contents/MacOS/cmux-cli"; do [ -x "$c" ] && { echo "$c"; return; }; done; }
pack() { tar -czf "$out/report.tgz" -C "$out" --exclude report.tgz . 2>/dev/null; }
# Every process this run started lives under $work: stop them all at exit, so no scratch app or daemon outlives the step.
# Earlier runs' scratch apps (any /tmp/persona-walk.* copy, only this script makes them) go too: one leaked copy holds 1.5 GB.
reap() { local pids; pids=$(pgrep -f "/persona-walk\.[A-Za-z0-9]{6}/" | grep -v "^$$\$" || true); [ -n "$pids" ] && { note "reap $(echo $pids)"; kill $pids 2>/dev/null; }; }
trap 'reap; pack' EXIT
inventory() { # inventory LABEL: every cmux process on the host (path, RSS), and memory pressure
  { echo "--- inventory $1"; ps -axo pid=,rss=,comm= | grep -i "cmux" | grep -v "scripts/measure/persona-walk"
    memory_pressure 2>/dev/null | tail -1; } >>"$log" 2>&1; }
inventory start; reap
# A step run without --artifact keeps no gallery: say so first, where the step's output starts.
note "artifact: $out/report.tgz (cmux-ci run ... --artifact $out/report.tgz keeps it); signin=$signin"

probe() {
  note "mode=probe host=$(hostname -s) user=$(id -un) uid=$(id -u)"
  note "console user: $(stat -f %Su /dev/console 2>/dev/null)"
  note "sw_vers: $(sw_vers -productVersion 2>/dev/null)"
  { echo "--- who"; who; echo "--- launchctl gui domain"; launchctl print "gui/$(id -u)" 2>&1 | head -5
    echo "--- displays"; system_profiler SPDisplaysDataType 2>&1 | grep -E "Resolution|Display Type|Online|Main" | head
    echo "--- cmux on PATH"; command -v cmux; cmux --version 2>&1 | head -3
    echo "--- installed apps"; ls -d /Applications/cmux*.app ~/Applications/cmux*.app 2>/dev/null
    echo "--- running cmux"; pgrep -fl 'cmux' | grep -v persona-walk | head
    echo "--- app bundle CLIs"; ls "/Applications/cmux NIGHTLY.app/Contents/Resources/bin" 2>&1 | head
    CLI=$(app_cli "/Applications/cmux NIGHTLY.app"); echo "cli=$CLI"
    if [ -n "$CLI" ]; then
      echo "--- computer-use status"; to 30 "$CLI" computer-use status 2>&1 | head -30
      echo "--- computer-use doctor"; to 60 "$CLI" computer-use doctor 2>&1 | head -60
    fi
    echo "--- screencapture"; to 20 screencapture -x "$out/shots/probe-screen.png" && echo ok
  } >>"$log" 2>&1
}

install_nightly() {
  local t0 url
  t0=$(now_ms)
  url=$(curl -fsSL "$appcast" | python3 -c 'import re,sys;m=re.findall(r"url=\"([^\"]+\.dmg)\"",sys.stdin.read());print(m[0] if m else "")')
  [ -n "$url" ] || { note "FAIL no dmg in appcast"; return 1; }
  note "dmg $url"
  measure_download_nightly_dmg "$url" "$work/n.dmg" "cmux-measure/1" "PERSONA" || { note "FAIL download"; return 1; }
  hdiutil attach -nobrowse -readonly -mountpoint "$work/mnt" "$work/n.dmg" >/dev/null || { note "FAIL attach"; return 1; }
  local app; app=$(ls -d "$work"/mnt/*.app | head -1)
  mkdir -p "$work/Applications"; ditto "$app" "$work/Applications/$(basename "$app")"
  hdiutil detach "$work/mnt" >/dev/null 2>&1
  APP="$work/Applications/$(basename "$app")"
  note "installed $(basename "$APP") in $(( $(now_ms) - t0 )) ms"
  echo "{\"dmg\":\"$url\",\"install_ms\":$(( $(now_ms) - t0 ))}" >"$out/install.json"
}

# CuaDriver holds the fleet Mac's Screen Recording and Accessibility grants (a scratch app copy has none); its client
# finds the daemon under the account's own HOME, not the step's fresh one.
memory() { # memory LABEL PID: the app's physical footprint (what Force Quit shows) and every process the copy started
  { echo "--- memory $1"; footprint "$2" 2>&1 | grep -iE "footprint|phys" | head -3
    ps -axo pid=,ppid=,rss=,command= | grep "/persona-walk\.[A-Za-z0-9]\{6\}/" | grep -v grep | cut -c1-220; } >>"$log" 2>&1
  printf '{"label":"%s","footprint":"%s"}\n' "$1" "$(footprint "$2" 2>/dev/null | grep -i "footprint" | head -1 | tr -s ' ' | tr -d '"')" >>"$out/memory.jsonl"; }
CUA=/Applications/CuaDriver.app/Contents/MacOS/cua-driver
# A display worker's screen is virtual and nobody sits at it, which is the case cua-driver's own consent refusal names:
# CUA_DRIVER_ALLOW_CAPTURE_CONSENT_ALERT=1 lets it capture anyway (the alert shows on a screen no one watches), so no
# person has to click Allow there. It reaches a daemon this call starts; a daemon already running keeps its own env.
cua() { HOME=$(eval echo "~$(id -un)") to 30 env -u CFFIXED_USER_HOME CUA_DRIVER_ALLOW_CAPTURE_CONSENT_ALERT=1 "$CUA" call "$@"; }
# Without its Accessibility or Screen Recording grant cua answers permissions_pending and does nothing: the run is
# blind (no shot, no input), so it ends red (exit 3) instead of timing keystrokes that never arrived.
blind=0
# A worker without CuaDriver (its binary missing: every call exits 127) is as blind as one without the grants, and
# its STUCK lines would read as the app's; schedule with --label cua-driver-granted, and end red here otherwise.
[ "$mode" = probe ] || [ -x "$CUA" ] || { note "BLIND: no cua-driver at $CUA on this host (schedule with --label cua-driver-granted); no timing here is valid"; exit 3; }
pending() { grep -q 'permissions_pending' "$@" 2>/dev/null; }
# A worker whose console never answered macOS's capture prompt for CuaDriver gets direct_capture_consent_required on
# every shot while input still works: the run is not blind, but each shot is empty, so say so once per shot instead of
# a bare rc=1 (11-30: five empty shots on one worker read as a walk with pictures).
shots_blind=0
shot() { cua get_desktop_state "{\"screenshot_out_file\":\"$PWD/$out/shots/$1.png\"}" >"$out/state-$1.json" 2>&1; note "shot $1 rc=$?"
  if pending "$out/state-$1.json"; then blind=1; note "BLIND shot $1: cua-driver permissions_pending (no Accessibility or Screen Recording grant)"
  elif grep -q 'direct_capture_consent_required' "$out/state-$1.json" 2>/dev/null; then shots_blind=1
    note "NO PICTURE shot $1: this worker never gave CuaDriver screen-capture consent (its running cua-driver daemon lacks CUA_DRIVER_ALLOW_CAPTURE_CONSENT_ALERT=1); input still works"; fi; }
step() { # step NAME START_MS: one timed step in timings.json
  printf '{"step":"%s","ms":%s}\n' "$1" "$(( $(now_ms) - $2 ))" >>"$out/timings.jsonl"; note "step $1 $(( $(now_ms) - $2 )) ms"; }
sleep_s() { python3 -c "import time;time.sleep($1)"; }

# The app owns many windows (panels, menus) and replaces its main one after launch: re-list right before input and
# name the on-screen titled one, or cua refuses the target as ambiguous or stale.
main_window() {
  cua list_windows "{\"pid\":$pid}" >"$out/cua-windows-$1.json" 2>&1
  wid=$(python3 -c 'import json,sys;w=[x for x in json.load(open(sys.argv[1])).get("windows",[]) if x.get("is_on_screen") and x.get("title") and x.get("layer",0)==0];print(w[0]["window_id"] if w else "")' "$out/cua-windows-$1.json" 2>/dev/null)
  note "window_id=$wid ($1)"; }
# Input goes to the front window (delivery_mode foreground): the step holds the Mac's display alone, and the app keeps
# a second, untitled on-screen window over its main one, so cua refuses process-scoped keys as ambiguous
# (same_pid_keyboard_ambiguity). A refused input is a stuck point, never a timed step.
ui() { # ui TOOL ARGS_JSON_WITHOUT_BRACES: one input; fails when cua refuses it
  local o; o=$(cua "$1" "{\"pid\":$pid,\"window_id\":${wid:-0},\"delivery_mode\":\"foreground\",$2}" 2>&1); echo "$o" >>"$log"
  if echo "$o" | grep -q 'permissions_pending'; then
    blind=1; note "BLIND input not delivered ($1): cua-driver permissions_pending"; return 1; fi
  if echo "$o" | grep -qE '"(effect|status)" *: *"refused"'; then
    note "STUCK input refused ($1): $(echo "$o" | grep -o '"code" *: *"[^"]*"' | head -1)"; return 1; fi; }
keys() { # keys K...: one shortcut, e.g. keys cmd t
  local j; j=$(printf '"%s",' "$@"); ui hotkey "\"keys\":[${j%,}]"; }
typeln() { # typeln TEXT: type a line and press return
  ui type_text "\"text\":$(python3 -c 'import json,sys;print(json.dumps(sys.argv[1]))' "$1")" && ui press_key '"key":"return"'; }
shell_task() { # shell_task NAME SECONDS COMMAND: type COMMAND into the focused terminal; done when its marker appears
  local name=$1 secs=$2 cmd=$3 t m="$work/marker-$1"
  t=$(now_ms); typeln "$cmd; touch $m"
  for _ in $(seq 1 $(( secs * 4 ))); do [ -e "$m" ] && { step "$name" "$t"; return 0; }; sleep_s 0.25; done
  note "STUCK $name: no shell ran it in ${secs} s"; return 1; }
layout() { # layout LABEL: what the scratch app's daemon says is open (its own HOME and TMPDIR, so its own socket)
  [ -n "$cli" ] || return 0
  HOME="$work/home" TMPDIR="$work/tmp/" to 15 "$cli" identify >"$out/tree-$1.txt" 2>&1
  terminals=$(grep -ciE 'terminal|surface|pane' "$out/tree-$1.txt" 2>/dev/null | head -1); terminals=${terminals:-0}
  note "layout $1: $terminals terminal lines"; }

launch() { # launch: open the scratch copy as a brand-new person (own HOME and TMPDIR); sets pid, waits for a window
  local t; t=$(now_ms)
  # A fresh person has no cmux state: own HOME and TMPDIR (the daemon socket is under TMPDIR, keyed by uid, so a
  # NIGHTLY already running as this user would otherwise serve this copy its sessions).
  open -n --env HOME="$work/home" --env TMPDIR="$work/tmp/" --env CFFIXED_USER_HOME="$work/home" ${route_env[@]+"${route_env[@]}"} -a "$APP" 2>>"$log"
  pid=""; local win=""
  for _ in $(seq 1 240); do
    [ -n "$pid" ] || pid=$(pgrep -nf "$APP/Contents/MacOS/" || true)
    if [ -n "$pid" ] && cua list_windows "{\"pid\":$pid}" >"$out/cua-windows.json" 2>&1 && grep -q '"window_id"\|"windowId"\|"id"' "$out/cua-windows.json"; then win=1; break; fi
    sleep_s 0.25
  done
  [ -n "$win" ] && step "${1:-first_window}" "$t" || note "STUCK no window in 60 s (pid=$pid)"; }

p0() {
  probe
  { echo "--- cua-driver"; ls -l "$CUA"; HOME=$(eval echo "~$(id -un)") to 20 "$CUA" --help 2>&1 | head -40; } >>"$log" 2>&1
  local t
  t=$(now_ms); install_nightly || return 1; step install "$t"
  cli=$(app_cli "$APP"); note "scratch cli=$cli"
  inventory before-launch
  mkdir -p "$work/home" "$work/tmp"
  launch first_window
  memory first-window "$pid"
  shot 01-first-window
  [ "$blind" = 1 ] && { note "STOP blind: nothing below would be delivered or timed"; return 3; }
  sleep_s 5
  shot 02-after-5s
  memory after-5s "$pid"
  main_window first
  # A fresh person's first window can be the intro walk (Make cmux Yours): a casual person presses Skip and then types.
  # Its outcomes log says it is open (last row "ending":"started"); one Skip ends it (OnboardingModel.skipStep).
  # Before this the walk typed into the intro on screen 0, so every shell step after read STUCK (11-30).
  local intro="$work/home/Library/Application Support/com.cmuxterm.app.nightly/intro-walk/outcomes.jsonl"
  intro_open() { [ -s "$intro" ] && tail -1 "$intro" | grep -q '"ending":"started"'; }
  if intro_open; then
    t=$(now_ms); note "intro walk open ($(tail -1 "$intro" | grep -o '"screen":[0-9]*')): pressing Skip"
    HOME=$(eval echo "~$(id -un)") to 60 env -u CFFIXED_USER_HOME python3 scripts/measure/persona-walk-cua-session.py \
      "$CUA" press-label "$pid" "${wid:-0}" Skip >>"$log" 2>&1 || note "STUCK intro: no Skip button the driver could press"
    for _ in $(seq 1 20); do intro_open || break; sleep_s 0.25; done
    if intro_open; then note "STUCK intro: still open 5 s after Skip"; else step intro_skip "$t"; fi
    shot 02b-after-intro; main_window after-intro
  fi
  # P0 task 1: a person types their first command into whatever the app shows.
  t=$(now_ms)
  typeln "echo persona-ok" && { sleep_s 1; step first_command "$t"; }
  shot 03-first-command
  # The intro still open here (Skip missed it, or it opened late): the typed line reached no shell and no chat.
  if intro_open; then
    note "STUCK first_command: the intro walk was still open ($(tail -1 "$intro" | grep -o '"screen":[0-9]*')); the typed line reached no shell or chat"; fi
  [ -n "$cli" ] && to 30 "$cli" computer-use status >"$out/cu-status.txt" 2>&1
  # The Chief's answer to the first message: a failed turn is a stuck point (the person reached no value).
  # The failure lands a few seconds after the send: look for up to 20 s.
  local failed="" _i
  for _i in $(seq 1 40); do
    failed=$(grep -rhao '"text":"the turn failed ([^"]\{0,160\}' "$work/home/.cmux/chief" 2>/dev/null | head -1 | cut -c9-)
    [ -n "$failed" ] && break; sleep_s 0.5
  done
  [ -n "$failed" ] && note "STUCK first message: $failed"
  return 0  # a stuck point is a finding, not an end: the casual and hardcore tasks still run
}

route_on() { # signin=route: quit the signed-out app, stop its daemon, relaunch with the signing route in its env
  [ "$signin" = route ] || return 0
  curl -fsS -m 10 -o /dev/null "$base_url/_subrouter/ready" 2>>"$log" && note "route ready: $base_url" ||
    note "route NOT ready: $base_url/_subrouter/ready (chat steps below may still fail signed out)"
  keys cmd q; sleep_s 1.5; keys cmd q; sleep_s 1
  for _ in $(seq 1 60); do ps -p "$pid" >/dev/null 2>&1 || break; sleep_s 0.5; done
  # The daemon outlives the app and keeps the env it started with: stop this run's processes (all under $work).
  local pids; pids=$(pgrep -f "$work/" || true); [ -n "$pids" ] && { note "route: stop $(echo $pids)"; kill $pids 2>/dev/null; sleep_s 2; }
  route_env=(--env "ANTHROPIC_BASE_URL=$base_url" --env "ANTHROPIC_API_KEY=sk-ant-placeholder-the-route-signs"
    --env "CLAUDE_CONFIG_DIR=$work/home/.claude" --env "DISABLE_AUTOUPDATER=1")
  launch signed_window
  sleep_s 3; main_window signed; shot 03b-signed-relaunch
  return 0
}

p0_casual() { # P0 tasks 1-2 (and 4's paste and Find), mouse-free but default settings
  layout start
  # A terminal person's first move in a new app: a new tab, expecting a shell prompt in it.
  main_window tab; keys ctrl '`'; sleep_s 1; main_window tab
  shell_task shell_in_new_tab 10 "echo persona-shell" && shot 04-new-tab
  keys ctrl '`'; sleep_s 0.5; keys ctrl '`'; sleep_s 0.5; main_window tabs
  shell_task third_tab 10 "true"
  keys cmd d; sleep_s 1; main_window split
  shell_task split 10 "true" && shot 05-split
  keys cmd shift "["; sleep_s 0.5
  shell_task switch_tab 10 "true"
  layout casual
  # Task 4: a long log in the scrollback, then Find in it.
  shell_task paste_2000_lines 20 "seq -f 'log line %g' 1 2000"
  t=$(now_ms); keys cmd f; sleep_s 0.5; main_window find
  ui type_text '"text":"log line 1999"' && { sleep_s 1; step find_typed "$t"; }; shot 06-find
  keys escape; sleep_s 0.3
  # Task 5's first half: Settings opens.
  t=$(now_ms); keys cmd "," && { sleep_s 2; step settings_open "$t"; }; shot 07-settings
  keys cmd w; sleep_s 0.5; main_window after-settings
  [ "$shots_blind" = 1 ] && note "NO PICTURES: every shot above is empty (capture consent); read STUCK and step lines only"
  memory after-casual "$pid"
  return 0
}

p0_hardcore() { # P0 task 7, and task 6: quit and reopen
  # A million lines through the terminal: the time until the shell has a prompt again.
  shell_task million_lines 120 "yes persona | head -1000000"
  local t; t=$(now_ms)
  for _ in $(seq 1 17); do keys ctrl '`'; sleep_s 0.2; done
  main_window twenty
  shell_task twenty_tabs 15 "true"
  step open_17_tabs "$t"; shot 08-twenty-tabs
  memory twenty-tabs "$pid"
  layout before-quit
  local before=$terminals
  keys cmd q; sleep_s 1.5; main_window quit; shot 08b-quit-asks; keys cmd q; sleep_s 1
  for _ in $(seq 1 60); do ps -p "$pid" >/dev/null 2>&1 || break; sleep_s 0.5; done
  ps -p "$pid" >/dev/null 2>&1 && note "STUCK quit: the app was still running 30 s after Cmd-Q"
  launch reopen_window
  sleep_s 3; main_window reopen; shot 09-reopened
  layout after-reopen
  shell_task shell_after_reopen 15 "true"
  memory after-reopen "$pid"
}

seen() { # seen NAME SECONDS START_MS TEXT: done when TEXT is on screen (cua's desktop state), else a STUCK line
  local name=$1 secs=$2 t=$3 text=$4 f="$out/state-seen-$1.json"
  for _ in $(seq 1 $(( secs * 2 ))); do
    cua get_desktop_state '{}' >"$f" 2>&1
    pending "$f" && { blind=1; note "BLIND $name: cua-driver permissions_pending"; return 1; }
    grep -qF -- "$text" "$f" && { step "$name" "$t"; return 0; }
    sleep_s 0.5
  done
  note "STUCK $name: \"$text\" not on screen in ${secs} s"; return 1; }

p1() { # P1 tasks 1-4: chats by hand, beside the terminal (signed out unless signin=route)
  local t err="bash: persona-p1-tool: command not found"
  # Task 1: a chat beside the terminal. Cmd-T opens the New page on Agent chat; the person types into it.
  main_window chat; t=$(now_ms); keys cmd t; sleep_s 1; main_window chat
  # Task 2: paste an error from the terminal and ask about it (the reply may fail signed out; the question must land).
  printf 'what does this mean? %s' "$err" | pbcopy
  keys cmd v && ui press_key '"key":"return"'
  seen first_chat_question 15 "$t" "persona-p1-tool"; shot 10-first-chat
  # Task 3: a second chat for another topic, by hand.
  t=$(now_ms); keys cmd t; sleep_s 1; main_window chat2
  typeln "persona-p1-second: how do I list open ports on a Mac?"
  seen second_chat 15 "$t" "persona-p1-second"; shot 11-second-chat
  # Task 3, the next day: find the first chat again. The person opens the palette and searches their chats.
  t=$(now_ms); keys cmd shift p; sleep_s 0.7; main_window palette
  ui type_text '"text":"Search Agent Chats"' && ui press_key '"key":"return"'; sleep_s 0.7; main_window search
  ui type_text '"text":"persona-p1-tool"' && ui press_key '"key":"return"'; sleep_s 1
  seen find_first_chat 15 "$t" "persona-p1-tool"; shot 12-find-first-chat
  # Task 4: attach a file: copy it in Finder's way (a file URL on the pasteboard) and paste into the composer.
  echo "persona p1 attachment" >"$work/persona-p1-notes.txt"
  osascript -e "set the clipboard to (POSIX file \"$work/persona-p1-notes.txt\")" >>"$log" 2>&1
  t=$(now_ms); main_window attach; keys cmd v; sleep_s 1
  seen attach_file 10 "$t" "persona-p1-notes"; shot 13-attach
  memory after-p1 "$pid"
  return 0
}

finish() {
  memory after-walk "$pid"
  inventory after-walk
  # What the app wrote for this fresh person (the Chief's error, daemon logs): text logs only, size-capped. The home is
  # the run's own, so it holds no credentials.
  ( cd "$work/home" && find . -type f \( -name '*.log' -o -name '*.jsonl' -o -name '*.txt' \) -size -2M 2>/dev/null | head -200 |
      tar -czf "$work/home-logs.tgz" -T - 2>/dev/null ); cp "$work/home-logs.tgz" "$out/" 2>/dev/null
  find "$work/home" -maxdepth 4 2>/dev/null | sed "s|$work/home|~|" | head -200 >"$out/home-tree.txt"
}

pid=""; wid=""; cli=""; terminals=0
case "$mode" in
  probe) probe ;;
  p0) p0 && finish ;;
  p0-casual) p0 && p0_casual; finish ;;
  p0-hardcore) p0 && p0_casual && p0_hardcore; finish ;;
  p1) p0 && route_on && p1; finish ;;
  p1-casual) p0 && route_on && p1 && p0_casual; finish ;;
  p2) . scripts/measure/persona-walk-p2.sh; p0 && route_on && p2; finish ;;  # P2 (2025): claude in two worktree tabs, needs-you
  *) echo "unknown mode $mode" >&2; exit 2 ;;
esac
[ "$blind" = 1 ] && { note "done BLIND: this host's cua-driver lacks its grants; no timing here is valid"; exit 3; }
note "done"
