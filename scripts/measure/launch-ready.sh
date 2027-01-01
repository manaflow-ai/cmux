#!/usr/bin/env bash
# What a person sees when cmux NEXT opens from the Dock (CMUX-629 "startup time less than 100ms", CMUX-631 "app
# bounces on the dock once when it opens"), timed from outside the app on a fleet Mac's console session:
#   cmux-ci run --class exclusive --measurement --label measure --display --key KEY \
#     --script scripts/measure/launch-ready.sh --ref <sha> [--arg=dmg=nightly|URL|build] [--arg=base=<sha>] \
#     [--arg=head=<sha>] [--arg=runs=5] [--arg=profile=1] --artifact .build/launch-ready/report.tgz --timeout 3600
#   dmg=nightly  the newest build the NIGHTLY feed offers (default); dmg=https://... one DMG
#   dmg=build    this checkout built as nightly-fresh-launch.sh builds it (a tagged Release app, ad-hoc signed)
#   base=SHA     with dmg=build: SHA built too, its runs interleaved with this checkout's (base 1, head 1, ...)
#                A base that is the head's commit is dropped: the head runs alone (a second copy of the same build
#                in its own home never got a loaded topology at its first launch, so it measured an unseeded app)
#   head=SHA     with dmg=build: build SHA as the head instead of this checkout (a pull request's head: the controller
#                runs this script only at a commit of feat-cmux-next, so an A/B of a PR names it here)
#   dmg=swap     each side a clone of ONE signed nightly with only its executable and resource bundles built Release at
#                the side's commit (head=, else this checkout; base= too when given, or base=nightly for the nightly's
#                own binary), every side re-sealed ad hoc the same way (scripts/measure/swap-nightly.sh). Refused, exit 3,
#                when a commit changes what a swap cannot carry. nightly=URL|sha256:HEX pins that nightly (default newest)
#   runs=N       measured relaunches per side (1 to 10, default 5), after one priming launch
#   session=stress3  before the measured relaunches, each side's home gets a 3-window, 60-workspace session: one more
#                launch after the priming one, in which launch-ready-seed.py opens 3 windows, makes 60 workspaces across
#                them (a terminal each), shows Home in the front window and quits with Keep Sessions (LR-SEED). The
#                default, session=small, measures the priming launch's session (one window on Home).
#   workspaces=N with session=stress3: exactly N workspaces reported by snapshot.get, including Home and the initial
#                windows' workspaces (1 to 200; at least the initial fixture's total). Without it, add 60 as before.
#   windows=N   with session=stress3: use 1 to 3 windows (default 3). windows=1 workspaces=5 and workspaces=120
#                compare workspace count with one window in both fixtures. LR-SEED reports the actual total.
#   profile=1    also record the first measured launch of each side with Instruments' Time Profiler (all processes)
#                and print its main thread from process start to the window on screen (launch-ready-profile.py); its
#                SIDE-run1.samples.json.gz in report.tgz names a nightly's stripped frames offline with --dsym
#   state=bare   every launch, the priming one included, starts with an empty home: nothing to restore, as a fresh
#                install's window after its copy's first exec (the priming launch pays that exec). Default state=kept:
#                the priming launch makes the home's state and every measured launch relaunches into it. With state=bare
#                the probe also opens a terminal once Home takes keys (window_usable): shell_requested, first_shell_live.
#   prerun=S     before each measured launch, one full run of the same copy and home that stays up S seconds after its
#                window shows (1 to 600; 60 for "a launch after a 60 s full run"), then quits as the measured ones do.
#                The time before main differs by case: 30 to 80 ms when launches follow each other closely, 600 to 1170
#                ms when about 60 s have passed since a full run began. Default prerun=0: launches back to back.
#   machines=N   before every launch after the priming one, each side's sidebar snapshot gets N Cloud machine sections
#                with no workspaces (0 to 200; default 0), as a person signed in to Cloud with N machines quits with
#                (launch-ready-machines.py, LR-MACHINES). A fleet Mac has no Cloud sign-in, so its own quits save none.
#   copy=fresh   each measured launch is the first exec of a new copy: just before it, the side's copy is deleted and
#                copied again from the DMG's (new files at the same path, the same code signature), as an update in
#                place leaves it. The home stays. Default copy=same: every launch runs the one copy.
#   labs=KEY     every side's home gets its own settings file, cmux-next.json with labs.KEY=true (the app reads it
#                through CMUX_NEXT_CONFIG_FILE): labs=launchShellFirst with base= measures a Labs toggle's launch against a
#                base without it (a base ignores a key it lacks). The priming launch applies it, so measured ones see it.
#   engines=E[,E2]  with a DMG (not dmg=build): one side per engine (chromium or webkit), named for it, each a copy of the
#                one DMG whose home has its own settings file, cmux-next.json with browser.defaultEngine=E (the app reads
#                it through CMUX_NEXT_CONFIG_FILE). engines=chromium,webkit interleaves Chromium as launch has it now with
#                Chromium not started at launch (AppDelegate starts it only for the chromium engine). After each launch
#                launch-ready-cef.py adds Chromium's start from the app's log (cef.ready, cef.initialize_start,
#                cef.initialize_dur, cef.load_dur, cef.map_dur, cef_started): a release build serves no debug.cef.
#   keychain=real  with dmg=build front=chat: use a disposable login keychain per arm. Give each tagged Release
#                bundle a bench identity that selects the real CEF keychain path. Require Chromium's own item
#                after seeding and a successful real-path lookup in every measured relaunch.
#   late=MS      a third side, late: its own copy of the head's DMG and its own home, interleaved after head, whose measured
#                launches wait MS ms (0 to 10000) between the previous launch's quit and their open request. It tells a
#                head cost that comes from overlapping the quit before it from one the head pays anyway. Default 0.
#   layout=1     with dmg=build: both sides built with --config bench (Release optimization with the debug.* commands)
#                and every launch samples its layout from the first on-screen frame (launch-ready.swift `layout`): the
#                window's frame and the sidebar's edge until neither changed for 1 s or 3 s passed. Each LR-RUN row gets
#                `layout`; LR-FRAMES per side: the median and highest move (points) and change count after the first frame.
#   layout=movequit  layout=1 in DEBUG builds (--config debug: sidebar-width is a DEBUG command), and just before every
#                quit the probe moves the window to the other of two frames and the sidebar to the other of two widths,
#                then quits at once: the next launch starts from a record the launch snapshot may lag (row `movequit`).
#                It times nothing a release build pays; read only its LR-FRAMES.

#   type=1       every launch types one key the moment its first window frame is in (the app's LaunchTypeProbe: a space,
#                then Delete, so the line stays as it was) and marks terminal.probe_key_typed, terminal_input_accepted (the
#                key left the app for the restored terminal's PTY) and terminal_echo (its echo came back): with front=tab,
#                launch to the first key echoed in the restored terminal (startup-tti). Needs a build with the probe.
#   record=1     with dmg=build (built --config bench): every measured launch records its windows from the first frame
#                (`--record-launch`, DebugWindowRecord) and the summary heads each side with its medians as
#                LR-PERCEIVED SIDE settled_match_ms=... shift_score=... tti_ms=... first_frame_is_final=... recorded=N/M
#                (launch_shift.py: time to a frame that already looks done, CLS-style shift score, first input taken)
#   preflight=1  just before the first launch, ~10 s of top: a system indexer (launch-ready-preflight.sh's INDEXERS)
#                above preflight_cpu=N % CPU (default 30), or cmux-ci's CMUX_CI_HOST_NOISY=1, fails the step with
#                LR-HOT-HOST and exit 5. preflight=0 skips it.
#   keys=1       each measured launch types into the app from the moment its window shows: one key every 100 ms (a-z
#                then 0-9, 36 at most, posted to the app's pid), 3 more once Home's first page is up and took keys, then
#                Return, and the probe reads the sent message back from the app's daemon. Its row carries first_key_ms
#                (when the earliest key the sent message holds went out, ms from process start), keys_sent, keys_landed
#                and keys_text; LR-KEYS SIDE MEDIAN N/M prints the side's median first_key_ms and how many of its M
#                launches sent a message holding any key. A keys=1 launch opens no terminal (state=bare's shell
#                request moves focus). It takes no front=tab: that launch reopens a terminal, which would take the keys
#                and run them as a command. Default keys=0: no keys.
#   other=URL|PATH  one more side, other: another app, from a DMG or zip URL (https) or an .app on this Mac, launched and
#                timed the same way, interleaved with head (head 1, other 1, ...). It has none of cmux's marks or socket
#                (launch-ready.swift `plain`): its row has the times read from outside (request_to_start,
#                finished_launching, window_on_screen, active), and app_log / app_log_at, every `NAME=N ms` the app logs
#                about its own launch (its unified log, `log stream` for its executable's process; launch-ready-applog.py).
#                Its restore is not judged. It takes no front=, session=stress3, snapshot=unknown, case=update, keys=1,
#                engines=, late= or dmg=build|swap. The whole step needs the console user's Aqua session (the windows
#                draw only there): without it, LR-FAIL no-aqua and exit 5. Run it with cmux-ci's --display.
#   floor=1      one more side, floor: the empty one-window AppKit app (hello-floor-app.sh, built here, ad hoc signed),
#                launched as a plain app after each measured side's launch (base 1, head 1, floor 1, ...). Its
#                finished_launching is the floor any AppKit app pays (cmux#60432); LR-OVER-FLOOR SIDE prints each
#                cmux side's finished_launching median minus the floor's from this same run, the number
#                goals/dock-no-bounce.md is held to (<= 25 ms). Works beside front=, session= and dmg=build|swap; takes
#                no case=update, copy=fresh or guest=1. Default floor=0.
#   purge=1      with copy=fresh: `sudo -n purge` before each measured launch, so its first exec also reads its files from
#                disk (LR-PURGE ok|refused per launch). Default purge=0.
#   video=1      a screen video of the measured launches (screencapture -v of the console session, Screen Recording
#                granted to the step's process): launches.mov in report.tgz, its first frame at video-start.txt's
#                VIDEO_START_EPOCH_MS; each LR-RUN row's start_epoch_ms places its launch in it. Default video=0.
#   preflight_wait=S  a hot host is checked again every 60 s for up to S s (default 900) before it fails the step: an
#                indexer's batch (mediaanalysisd at 70-200 %) often ends in minutes, and the builds before it took ~20.
#                A cmux-ci host_noisy=1 mark fails promptly after its diagnostics because that host condition cannot
#                clear during this step.
#   guest=1      a run on a person's own Mac while they work on it, beside their running NIGHTLY (Leo, 2026-11-20: "why
#                havent breakdowns of startup times ran on my cosmic things"). The copy gets its own bundle id
#                (<id>.launch-ready, re-signed ad hoc with no entitlements, its URL schemes and document types removed,
#                unregistered from LaunchServices at exit; LR-GUEST), so the defaults set aside, cleared and put back
#                are the guest's domain, never the NIGHTLY's; every launch opens without activating and with
#                CMUX_NEXT_NO_ACTIVATE=1 (the app drops every activation and opens its windows behind; no focus taken,
#                `active` stays null); and wait_load is skipped (the caller gates load and idle itself). Takes a DMG
#                (not dmg=build or dmg=swap) and no case=update, copy=fresh, late=, engines=, profile=1 or state=bare.
#                An ad hoc copy's time before main is not a Developer ID copy's: compare guest runs with guest runs.
# Each side gets one copy of the app and one home. The priming launch makes the home's state (a person's second
# launch on), then every measured launch is a relaunch through LaunchServices, activated, as a Dock click is.
# scripts/measure/launch-ready.swift times each one: finished_launching (the Dock's bounce ends), the first
# on-screen window, and the app's own marks. Prints LR-RUN per launch, LR-MEDIAN per side, LR-PROFILE with profile=1.
# Each launch waits (at most 10 min, LR-LOAD-WAIT) until the Mac's 1-minute load is under 8, then its row carries
# load_1m, the load just before it (LR-MEDIAN: the side's highest).
# Each side has its own app defaults (side_defaults, through launch-ready-defaults.py); the account's are set aside for
# the run and put back at its end. A launch that left a launch snapshot path outside its own side's home read the
# other side's state: LR-CROSS-ARM, and the step fails. Each row's front is what the launch had in front just before
# its quit; a measured launch whose front is not its side's previous launch's front did not reopen what was open last
# (Leo, 2026-11-17: "my recently opened thing"): an LR-FAIL row, counted in LR-REOPENED SIDE N/M. The stress3 seed
# writes its own front just before it quits the app. A launch whose previous launch left no readable front is an
# LR-SKIP, outside N/M.
# Restore cases (Leo, 2026-11-18: "fresh startup opening home is obv fine but if it's not first time and the user was
# on a workspace and a tab, obv just take them there"; "ofc reopening home if they were prev on home is fine"): each
# measured launch must land exactly where the person was, Home included. Each case's expectation is one entry of
# EXPECT in launch-ready-summary.py (LR-CASE, LR-REOPENED SIDE N/M):
#   state=fresh  the same as state=bare: no saved state, so Home
#   front=home|tab|chat  with state=kept (and any kept case below): the priming launch's front is made Home (a
#                workspace made, then Home shown), a terminal tab (a workspace made and left in front) or an agent chat
#                tab (palette.newAgentChat in that workspace, left in front) by launch-ready-seed.py --front, and every
#                measured launch must reopen that front: Home, or that (workspace, tab). front=chat is the case where
#                Chromium starts at launch, so launch-ready-cef.py's cef.* marks time it against the first frame. With
#                session=stress3 the stress seed leaves the same front: Home, or its last workspace's terminal tab
#                (front=tab: typing into a restored terminal of a large session, type=1 windows=1 workspaces=120)
#   case=update  with base= (dmg=build): base is the old copy, head the new one, both at head's path with head's home.
#                The priming launch and one launch before each measured one run the old copy (its state, its front);
#                then the copy is replaced by head's, whose first launch is measured (copy=fresh's first exec). It
#                must reopen the old copy's last front. Only head is measured.
#   daemon=cold  before each measured launch the side's kept daemons end, as a reboot ends them (state kept, daemon
#                cold): the launch must still reopen the last front. Default daemon=warm
#   snapshot=unknown  the launch snapshot's front workspace no longer exists in the daemon (same session, same registry
#                id, so not foreign): the priming launch leaves a tab in front (front=tab, the default here); its launch
#                snapshot file (cmuxNext.launchSnapshotPath.<session>) and defaults are kept; one more launch closes that
#                workspace through the control socket (closeWorkspace, launch-ready-seed.py --close-workspace KEY);
#                then, before each measured launch, the kept snapshot and defaults are put back. Expects Home
# Per side: LR-SURFACE SIDE first=<home|tabs> home_page_drawn=N/M, the surface the launches showed first; an A/B whose
# arms differ there prints LR-SURFACE-DIFF ...: not like for like.
set -uo pipefail
if [[ -f "$(dirname "${BASH_SOURCE[0]}")/nightly-dmg-cache.sh" ]]; then
  # shellcheck source=scripts/measure/nightly-dmg-cache.sh
  . "$(dirname "${BASH_SOURCE[0]}")/nightly-dmg-cache.sh"
fi

# preflight_host SCRIPT THRESHOLD WAIT_S: run the launch preflight, retrying transient system-indexer pressure while
# stopping immediately when cmux-ci marks the host noisy. The preflight output is printed before either decision so the
# rejection keeps its diagnostics.
preflight_host() {
  local script="$1" threshold="$2" limit="$3" waited=0 output status
  while :; do
    if output="$(bash "$script" "$threshold" 2>&1)"; then
      status=0
    else
      status=$?
    fi
    printf '%s\n' "$output"
    if (( status == 0 )); then return 0; fi
    if [[ "$output" == *"host_noisy=1"* ]]; then
      echo "LR-FAIL noisy host: cmux-ci marked this host loaded (preflight=0 skips this check)"
      return 5
    fi
    (( waited + 60 <= limit )) || {
      echo "LR-FAIL hot host: a system indexer above ${threshold}% CPU still after ${waited} s (preflight=0 skips this check)"
      return 5
    }
    sleep 60
    waited=$((waited + 60))
    echo "LR-PREFLIGHT waited ${waited} s"
  done
}

main() {
  cd "$(dirname "$0")/../.." || exit 3
  local out="$PWD/.build/launch-ready" other="" dmg=nightly nightly="" base="" headsha="" runs=5 profile=0 session=small workspaces="" windows=3 prerun=0 copy=same machines=0 late=0 engines="" labs="" config=release arg rc=0 i side floor=0

  local preflight=1 preflight_cpu=30 preflight_wait=900
  rm -rf "$out" && mkdir -p "$out" && chmod 0777 "$out"
  LR_PURGE=0 LR_STATE=kept LR_CASE="" LR_DAEMON=warm LR_SNAPSHOT=own LR_FRONT="" LR_KEYS=0 LR_VIDEO=0 LR_LAYOUT=0 LR_TYPE=0 LR_RECORD=0
  # Each side's control socket (SIDE.sock). A socket path must fit sun_path (104 bytes with its NUL), and on a fleet
  # worker "$out/home-SIDE/app.sock" is 112: the app bound no socket there and stress3's seed never got an answer.
  LR_SOCKETS="$(mktemp -d /tmp/lr.XXXXXX)" && chmod 0777 "$LR_SOCKETS" || exit 3
  LR_ASIDE="" LR_GUEST=0 LR_GUEST_APPS="" LR_KEYCHAIN=""
  trap 'rm -rf "$LR_SOCKETS"; guest_forget; defaults_restore "$out" || exit 4' EXIT
  for arg in "$@"; do
    case "$arg" in
      dmg=nightly|dmg=build|dmg=swap|dmg=https://*) dmg="${arg#dmg=}" ;;
      nightly=https://*|nightly=sha256:*) nightly="${arg#nightly=}" ;;
      base=*) base="${arg#base=}" ;;
      head=*) headsha="${arg#head=}" ;;
      runs=*) runs="${arg#runs=}" ;;
      profile=0|profile=1) profile="${arg#profile=}" ;;
      state=kept|state=bare) LR_STATE="${arg#state=}" ;;
      state=fresh) LR_STATE=bare ;;
      case=update) LR_CASE=update ;;
      daemon=warm|daemon=cold) LR_DAEMON="${arg#daemon=}" ;;
      snapshot=own|snapshot=unknown) LR_SNAPSHOT="${arg#snapshot=}" ;;
      front=home|front=tab|front=chat) LR_FRONT="${arg#front=}" ;;
      keys=0|keys=1) LR_KEYS="${arg#keys=}" ;;
      video=0|video=1) LR_VIDEO="${arg#video=}" ;;
      session=small|session=stress3) session="${arg#session=}" ;;
      prerun=*) prerun="${arg#prerun=}" ;;
      copy=same|copy=fresh) copy="${arg#copy=}" ;;
      late=*) late="${arg#late=}" ;;
      machines=*) machines="${arg#machines=}" ;;
      workspaces=*) workspaces="${arg#workspaces=}" ;;
      windows=*) windows="${arg#windows=}" ;;
      engines=*) engines="${arg#engines=}" ;;
      keychain=real) LR_KEYCHAIN=real-keychain ;;
      labs=*) labs="${arg#labs=}" ;;
      preflight_wait=*) preflight_wait="${arg#preflight_wait=}" ;;
      preflight=0|preflight=1) preflight="${arg#preflight=}" ;;
      preflight_cpu=*) preflight_cpu="${arg#preflight_cpu=}" ;;
      layout=0|layout=1|layout=movequit) LR_LAYOUT="${arg#layout=}" ;;
      guest=0|guest=1) LR_GUEST="${arg#guest=}" ;;
      type=0|type=1) LR_TYPE="${arg#type=}" ;;
      other=*) other="${arg#other=}" ;;
      floor=0|floor=1) floor="${arg#floor=}" ;;
      purge=0|purge=1) LR_PURGE="${arg#purge=}" ;;
      record=0|record=1) LR_RECORD="${arg#record=}" ;;
      *) echo "unknown argument: $arg" >&2; exit 2 ;;
    esac
  done
  [[ "$runs" =~ ^([1-9]|10)$ ]] || { echo "runs= must be 1 to 10" >&2; exit 2; }
  [[ "$LR_LAYOUT" == 0 || "$dmg" == build ]] || { echo "layout= takes dmg=build (the sidebar edge needs a bench or debug build)" >&2; exit 2; }
  [[ "$LR_RECORD" == 0 || "$dmg" == build ]] || { echo "record= takes dmg=build (--record-launch needs a bench or debug build)" >&2; exit 2; }
  [[ "$LR_RECORD" == 1 && "$LR_LAYOUT" != movequit ]] && config=bench
  [[ "$LR_LAYOUT" == 1 ]] && config=bench
  [[ "$LR_LAYOUT" == movequit ]] && config=debug
  [[ "$machines" =~ ^[0-9]+$ && "$machines" -le 200 ]] || { echo "machines= takes 0 to 200" >&2; exit 2; }
  [[ -z "$workspaces" || ( "$workspaces" =~ ^[1-9][0-9]*$ && "$workspaces" -le 200 ) ]] || { echo "workspaces= takes 1 to 200" >&2; exit 2; }
  [[ "$windows" =~ ^[1-3]$ ]] || { echo "windows= takes 1 to 3" >&2; exit 2; }
  [[ "$session" == stress3 || ( -z "$workspaces" && "$windows" == 3 ) ]] || { echo "workspaces= and windows= size session=stress3" >&2; exit 2; }
  LR_WORKSPACES="$workspaces"
  LR_WINDOWS="$windows"
  [[ "$preflight_cpu" =~ ^[1-9][0-9]*$ ]] || { echo "preflight_cpu= takes a whole percent >= 1" >&2; exit 2; }
  [[ "$preflight_wait" =~ ^[0-9]+$ && "$preflight_wait" -le 3600 ]] || { echo "preflight_wait= takes 0 to 3600 s" >&2; exit 2; }
  [[ "$LR_STATE" == kept || ( "$session" == small && "$machines" == 0 ) ]] \
    || { echo "state=bare empties the home before each launch: it takes no session=$session or machines=$machines" >&2; exit 2; }
  [[ "$prerun" =~ ^[0-9]+$ && "$prerun" -le 600 ]] || { echo "prerun= takes 0 to 600 seconds" >&2; exit 2; }
  [[ "$late" =~ ^[0-9]+$ && "$late" -le 10000 ]] || { echo "late= takes 0 to 10000 ms" >&2; exit 2; }
  LR_LATE="$late"
  [[ -z "$base" || ( "$dmg" =~ ^(build|swap)$ && "$base" =~ ^[0-9a-f]{40}$ ) || "$dmg:$base" == swap:nightly ]] \
    || { echo "base= takes a 40-hex commit, with dmg=build or dmg=swap (or nightly, with dmg=swap)" >&2; exit 2; }
  [[ -z "$headsha" || ( "$dmg" =~ ^(build|swap)$ && "$headsha" =~ ^[0-9a-f]{40}$ ) ]] || { echo "head= takes a 40-hex commit, with dmg=build or dmg=swap" >&2; exit 2; }
  [[ -z "$labs" || ( -z "$engines" && "$labs" =~ ^[A-Za-z][A-Za-z0-9]{0,63}$ ) ]] \
    || { echo "labs= takes one Labs setting key (letters and digits), without engines=" >&2; exit 2; }
  [[ -z "$engines" || "$late" == 0 ]] || { echo "engines= takes no late= (the late side would have no engine of its own)" >&2; exit 2; }
  [[ -z "$engines" || ( ! "$dmg" =~ ^(build|swap)$ && "$engines" =~ ^(chromium|webkit)(,(chromium|webkit))?$ && "$engines" != chromium,chromium && "$engines" != webkit,webkit ) ]] \
    || { echo "engines= takes chromium, webkit or both (comma), with a DMG (not dmg=build or dmg=swap)" >&2; exit 2; }
  case_args_ok "$base" "$session" || exit 2
  other_args_ok "$other" "$dmg" "$session" "$engines" "$late" || exit 2
  [[ "$LR_PURGE" == 0 || "$copy" == fresh ]] || { echo "purge=1 takes copy=fresh" >&2; exit 2; }
  guest_args_ok "$dmg" "$copy" "$late" "$engines" "$profile" || exit 2
  keychain_args_ok "$dmg" "$copy" "$late" "$floor" || exit 2
  [[ "$floor" == 0 || ( "$LR_CASE" != update && "$copy" == same && "$LR_GUEST" == 0 ) ]] \
    || { echo "floor=1 takes no case=update, copy=fresh or guest=1 (the floor app is built here, not copied from a DMG)" >&2; exit 2; }
  if [[ "$LR_SNAPSHOT" == unknown ]]; then LR_FRONT=tab; fi # the workspace closed is the priming launch's front tab's
  echo "LR state $LR_STATE"
  echo "LR case case=${LR_CASE:-none} daemon=$LR_DAEMON snapshot=$LR_SNAPSHOT front=${LR_FRONT:-as-left}"
  [[ "$LR_KEYS" == 0 ]] || echo "LR keys 1: one key per 100 ms from the window, then Return, read back from the daemon"
  echo "LR host $(hostname -s) chip=\"$(sysctl -n machdep.cpu.brand_string)\" macOS $(sw_vers -productVersion) session $(launchctl managername)"
  if [[ -n "$other" ]]; then
    local aqua; aqua="$(GITHUB_WORKSPACE="$PWD" scripts/ci/frame-pacing/console-session.sh launchctl managername 2>/dev/null)"
    echo "LR-AQUA ${aqua:-unknown}"
    [[ "$aqua" == Aqua ]] || { echo "LR-FAIL no-aqua: the launches would run outside the console user's Aqua session (${aqua:-unknown}), where windows may not draw; submit with --display"; exit 5; }
  fi
  # Everything this run reads from the checkout is compiled or copied now: the builds below check out other commits.
  xcrun swiftc -O -o "$out/launch-ready" scripts/measure/launch-ready.swift >"$out/swiftc.log" 2>&1 \
    || { echo "LR probe build failed"; cat "$out/swiftc.log"; exit 3; }
  cp scripts/measure/launch-ready-profile.py "$out/profile.py"
  cp scripts/measure/launch-ready-seed.py "$out/seed.py"
  cp scripts/measure/launch-ready-machines.py "$out/machines.py"
  cp scripts/measure/launch-ready-defaults.py "$out/defaults.py"
  cp scripts/measure/launch-ready-preflight.sh "$out/preflight.sh"
  cp scripts/measure/hello-floor-app.sh "$out/hello-floor-app.sh" # floor=1's app

  cp scripts/measure/launch-ready-summary.py "$out/summary.py"
  cp scripts/cmux-next/launch_shift.py "$out/launch_shift.py" # summary.py's PERCEIVED numbers (record=1)
  cp scripts/ci/fresh_home_launch_smoke.py "$out/fresh_home_launch_smoke.py"
  cp scripts/ci/apfs_clone.py "$out/apfs_clone.py" # fresh_home_launch_smoke.py imports it beside itself
  cp scripts/ci/ci_process_tree.py "$out/ci_process_tree.py" # and this one (run_bounded)
  cp scripts/measure/launch-ready-cef.py "$out/cef.py"
  cp scripts/measure/launch-ready-applog.py "$out/applog.py"
  echo "LR session $session workspaces ${workspaces:-add60} windows $windows prerun $prerun copy $copy machines $machines engines ${engines:-none}"
  local sides=(head)
  if [[ -n "$engines" ]]; then
    IFS=, read -r -a sides < <(printf '%s\n' "$engines")
    for side in "${sides[@]}"; do
      mkdir -p "$out/home-$side" && chmod 0777 "$out/home-$side"
      printf '{"browser": {"defaultEngine": "%s"}}\n' "$side" >"$out/home-$side/cmux-next.json" && chmod 0666 "$out/home-$side/cmux-next.json" || exit 3
    done
  fi
  if [[ -n "$labs" ]]; then echo "LR labs $labs=true"; fi
  if [[ "$dmg" == swap ]]; then
    source scripts/measure/swap-nightly.sh
    swap_nightly "$out" "$nightly" ${base:+base="$base"} head="${headsha:-$(git rev-parse HEAD)}" || exit 3
    [[ -z "$base" ]] || sides=(base head)
  elif [[ "$dmg" == build ]]; then
    # nightly-fresh-launch.sh's build_dmg, without running its main. From a file: macOS's bash 3.2 sources nothing
    # from a process substitution.
    sed '/^main "\$@"; exit \$?$/d' scripts/measure/nightly-fresh-launch.sh >"$out/nightly-fresh-launch-lib.sh"
    source "$out/nightly-fresh-launch-lib.sh"
    declare -F build_dmg >/dev/null || { echo "LR build_dmg missing from nightly-fresh-launch.sh"; exit 3; }
    # build_dmg resolves each side's acpmux with this copy: a base commit may predate resolve-acpmux.sh. Each side's
    # Screen Sharing helper phase runs this copy too (NFL_SCREEN_HELPER_PHASE).
    cp scripts/cmux-next/resolve-acpmux.sh "$out/resolve-acpmux.sh" && export NFL_RESOLVE_ACPMUX="$out/resolve-acpmux.sh"
    cp scripts/cmux-next/bundle-screen-sharing-helper.sh "$out/bundle-screen-sharing-helper.sh" \
      && export NFL_SCREEN_HELPER_PHASE="$out/bundle-screen-sharing-helper.sh"
    # The fetch is bounded (LR_FETCH_TIMEOUT_S, 300 s, 0 for none): an unbounded fetch here ran until the controller
    # stopped the step as hung at 45 min (606ea6ca3079c5f39217978f, 8eaeaaa22bdbf3867f1da4ee, 2026-11-27).
    cp scripts/ci/timeout.sh "$out/timeout.sh" || exit 3
    local here; here="$(git rev-parse HEAD)"
    local head="${headsha:-$here}" want depth=()
    # A fleet step's source is a shallow checkout: a full-depth fetch of one commit there negotiates the whole history
    # and ran past the 300 s bound on two Macs (a47d8e2d8f94cffa404db75f, f27b5f47, 2026-11-29). Same rule as
    # nightly-fresh-launch.sh's build_ab: a full clone stays full.
    [[ "$(git rev-parse --is-shallow-repository 2>/dev/null)" == true ]] && depth=(--depth=1)
    for want in $base $head; do
      git cat-file -e "$want^{commit}" 2>/dev/null \
        || GIT_TERMINAL_PROMPT=0 measure_quiet "LR fetch $want" "$out/fetch.log" "$out/timeout.sh" --kill-after=15 "${LR_FETCH_TIMEOUT_S:-300}" \
          git -c http.lowSpeedLimit=1 -c http.lowSpeedTime=20 fetch --quiet --recurse-submodules=no ${depth[@]+"${depth[@]}"} https://github.com/manaflow-ai/cmux.git "$want" \
        || { echo "LR cannot fetch $want in ${LR_FETCH_TIMEOUT_S:-300} s: $(tail -n 3 "$out/fetch.log" 2>/dev/null)"; exit 3; }
    done
    if [[ -n "$base" && "$LR_CASE" != update && "$(git rev-parse "$base^{commit}")" == "$(git rev-parse "$head^{commit}")" ]]; then
      echo "LR one build: base is head ($head), so the head runs alone"
      base=""
    fi
    if [[ -n "$base" ]]; then
      git -c advice.detachedHead=false checkout --quiet --detach "$base" || exit 3
      build_dmg "$out" base "$config" "$LR_KEYCHAIN"; rc=$?
      [[ $rc == 0 ]] || { git -c advice.detachedHead=false checkout --quiet --detach "$here"; exit "$rc"; }
      sides=(base head)
    fi
    git -c advice.detachedHead=false checkout --quiet --detach "$head" || exit 3
    build_dmg "$out" head "$config" "$LR_KEYCHAIN"; rc=$?
    git -c advice.detachedHead=false checkout --quiet --detach "$here" || exit 3
    [[ $rc == 0 ]] || exit "$rc"
  else
    if [[ "$dmg" == nightly ]]; then
      dmg="$(curl -fsSL --proto '=https' --retry 3 --retry-all-errors -H "Cache-Control: no-cache" https://files-next.cmux.com/nightly-next/appcast-arm64.xml \
        | grep -oE 'url="https://[^"]+-macos-arm64-[0-9]+\.dmg"' | head -1 | cut -d'"' -f2)"
    fi
    [[ "$dmg" == https://* ]] || { echo "LR no nightly DMG in the feed"; exit 3; }
    echo "LR dmg $dmg"
    if declare -F measure_download_nightly_dmg >/dev/null 2>&1; then
      measure_download_nightly_dmg "$dmg" "$out/head.dmg" cmux-launch-ready/1 "LR" || { echo "LR download failed"; exit 3; }
    else
      curl -fsSL --proto '=https' --retry 3 --retry-all-errors -A cmux-launch-ready/1 -o "$out/head.dmg" "$dmg" || { echo "LR download failed"; exit 3; }
    fi
  fi
  source scripts/ci/lib/signing-runtime-guard.sh
  cmux_signing_runtime_guard || exit 3
  [[ "$late" == 0 ]] || sides+=(late)
  if [[ -n "$other" ]]; then other_fetch "$out" "$other" || exit 3; sides+=(other); fi
  if [[ "$floor" == 1 ]]; then floor_build "$out" || exit 3; sides+=(floor); fi

  # A system indexer busy now (mediaanalysisd, Spotlight) voids every launch: fail in ~10 s, not after the run.
  if [[ "$preflight" == 1 ]]; then
    preflight_host "$out/preflight.sh" "$preflight_cpu" "$preflight_wait" || exit $?
  fi
  for side in "${sides[@]}"; do
    local mount="$out/mnt-$side" image="$side"
    [[ "$side" != late && -z "$engines" ]] || image=head # the late side, and every engines= side, runs the head's DMG
    mkdir -p "$mount" "$out/$side"
    if [[ -n "$labs" ]]; then
      mkdir -p "$out/home-$side" && chmod 0777 "$out/home-$side"
      printf '{"labs": {"%s": true}}\n' "$labs" >"$out/home-$side/cmux-next.json" && chmod 0666 "$out/home-$side/cmux-next.json" || exit 3
    fi
    local found
    if [[ "$side" == other ]]; then
      found="$(find "$out/other-src" -maxdepth 1 -name '*.app' | head -1)" # other_fetch's copy
    elif [[ "$side" == floor ]]; then
      found="$out/floor-src/HelloFloor.app" # floor_build's app
    elif [[ "$dmg" == swap ]]; then
      found="$(find "$out/swap-$image" -maxdepth 1 -name '*.app' | head -1)" # swap_nightly's sealed copy
    else
      hdiutil attach "$out/$image.dmg" -nobrowse -readonly -mountpoint "$mount" >/dev/null || { echo "LR attach $side failed"; exit 3; }
      found="$(find "$mount" -maxdepth 1 -name '*.app' | head -1)"
    fi
    ditto "$found" "$out/$side/$(basename "$found")" || exit 3
    if [[ "$copy" == fresh || "$LR_CASE" == update ]]; then mkdir -p "$out/$side-dmg" && ditto "$found" "$out/$side-dmg/$(basename "$found")" || exit 3; fi
    [[ "$dmg" == swap || "$side" == other || "$side" == floor ]] || hdiutil detach "$mount" >/dev/null || hdiutil detach -force "$mount" >/dev/null
    # guest=1: the copy's own bundle id before anything reads it (LR app, sign_line, defaults_aside, side_defaults).
    if [[ "$LR_GUEST" == 1 ]]; then guest_copy "$out" "$side" "$out/$side/$(basename "$found")" || exit 3; fi
    local info="$out/$side/$(basename "$found")/Contents/Info.plist"
    [[ -f "$info" ]] || { echo "LR-FAIL $side $(basename "$found") has no Contents/Info.plist"; exit 3; }
    echo "LR app $side $(basename "$found") $(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$info" 2>/dev/null)"
    sign_line "$side" "$out/$side/$(basename "$found")"
    if [[ -n "$LR_KEYCHAIN" ]]; then
      local bundle
      bundle="$(plutil -extract CFBundleIdentifier raw -o - "$info")" || exit 3
      [[ "$bundle" == "com.cmuxterm.launch-ready.nflab-$side" ]] \
        || { echo "LR-FAIL $side unexpected keychain benchmark identity: $bundle"; exit 3; }
      mkdir -p "$out/home-$side" && chmod 0777 "$out/home-$side" || exit 3
      keychain_command "$out" "$side" setup || exit 3
    fi
    defaults_aside "$out" "$out/$side/$(basename "$found")" || { echo "LR-FAIL $side defaults not set aside"; exit 3; }
    if [[ "$LR_CASE" == update && "$side" == base ]]; then continue; fi # the old copy: launched at head's path below
    if [[ "$LR_CASE" == update ]]; then old_copy "$out" "$side" || rc=1; fi
    if [[ "$side" == floor ]]; then probe "$out" "$side" prime 10 0 || rc=1; continue; fi # no cmux front, session or snapshot
    if [[ -n "$LR_FRONT" ]]; then front_prime "$out" "$side" || rc=1; else probe "$out" "$side" prime 10 0 || rc=1; fi
    if [[ "$session" == stress3 ]]; then seed "$out" "$side" || rc=1; fi
    if [[ -n "$LR_KEYCHAIN" ]]; then keychain_command "$out" "$side" verify "$bundle" || exit 3; fi
    if [[ "$LR_SNAPSHOT" == unknown ]]; then unknown_seed "$out" "$side" || rc=1; fi
  done
  if [[ "$LR_CASE" == update ]]; then sides=(head); fi
  local rec=""
  if [[ "$LR_VIDEO" == 1 ]]; then
    screencapture -v -x -V 3600 "$out/launches.mov" >"$out/video.log" 2>&1 &
    rec=$!
    echo "VIDEO_START_EPOCH_MS $(perl -MTime::HiRes=time -e 'printf "%d", time*1000')" >"$out/video-start.txt"
    sleep 2
    kill -0 "$rec" 2>/dev/null && echo "LR-VIDEO recording $out/launches.mov" || { echo "LR-VIDEO recorder did not start"; cat "$out/video.log"; rec=""; }
  fi
  for ((i = 1; i <= runs; i++)); do
    for side in "${sides[@]}"; do
      if [[ "$side" == floor ]]; then probe "$out" floor "run$i" 6 0 || rc=1; continue; fi # the empty AppKit app, plain
      if [[ "$prerun" != 0 ]]; then probe "$out" "$side" "full$i" "$prerun" 0 || rc=1; fi
      if [[ "$LR_CASE" == update ]]; then
        old_copy "$out" "$side" && probe "$out" "$side" "old$i" 6 0 || rc=1
      fi
      if [[ "$copy" == fresh || "$LR_CASE" == update ]]; then fresh_copy "$out" "$side" "$i" || rc=1; fi
      if [[ "$LR_PURGE" == 1 ]]; then
        if sudo -n /usr/sbin/purge 2>/dev/null; then echo "LR-PURGE $side run$i ok"; else echo "LR-PURGE $side run$i refused"; fi
      fi
      if [[ "$LR_SNAPSHOT" == unknown ]]; then unknown_restore "$out" "$side" || rc=1; fi
      probe "$out" "$side" "run$i" 6 "$([[ $profile == 1 && $i == 1 ]] && echo 1 || echo 0)" || rc=1
    done
  done
  if [[ -n "$rec" ]]; then # only the recorder this run started, by PID
    kill -INT "$rec" 2>/dev/null
    for _ in $(seq 1 30); do kill -0 "$rec" 2>/dev/null || break; sleep 1; done
    echo "LR-VIDEO $(ls -la "$out/launches.mov" 2>&1)"
  fi
  # Every process a launch left (the daemons a quit keeps): only ones started from this run's copies.
  end_left "$out/"
  [[ "$floor" == 0 ]] || rm -f /tmp/hello-floor-out.json /tmp/hello-floor-out.json.tmp # the floor app's own marks file
  # Each case's expectation, LR-REOPENED, LR-SURFACE and LR-SURFACE-DIFF: launch-ready-summary.py.
  python3 -I "$out/summary.py" "$out/runs.jsonl" --state "$LR_STATE" --case "$LR_CASE" --daemon "$LR_DAEMON" \
    --snapshot "$LR_SNAPSHOT" --front "$LR_FRONT" --keys "$LR_KEYS" --out "$out"
  tar -czf "$out.tgz" -C "$out" --exclude '*.dmg' --exclude '*.zip' --exclude '*.app' --exclude '*.trace' --exclude '*/Library/Keychains' . 2>/dev/null && mv "$out.tgz" "$out/report.tgz"
  exit "$rc"
}

# sign_line SIDE APP: LR-SIGN, how SIDE's copy is signed (codesign: signature, flags, team, first authority) and what
# Gatekeeper says of it (spctl's source), the checks a launch before main may wait on.
sign_line() {
  local cs gk
  cs="$(codesign -dv --verbose=2 "$2" 2>&1 | awk -F= '/^Signature=|^CodeDirectory|^TeamIdentifier=|^Authority=/ {
    if ($1 == "Authority" && seen++) next; sub(/^CodeDirectory v=[^ ]* size=[^ ]* /, "", $0); printf "%s; ", $0 }')"
  gk="$(spctl -a -vv -t exec "$2" 2>&1 | awk '/source=/ { sub(/.*source=/, ""); print; exit } /rejected/ { print "rejected"; exit }')"
  echo "LR-SIGN $1 ${cs:-no codesign output}gatekeeper=${gk:-unknown}"
}

# checker_cpu: the CPU ms so far of the processes that check code before it runs; checker_delta BEFORE AFTER: each
# one's ms between the two readings (a launch's checks, plus whatever else they did in those seconds).
checker_cpu() {
  ps -axo time=,comm= | awk '{ n = $NF; sub(".*/", "", n); k = split($1, t, ":"); s = 0
    for (i = 1; i <= k; i++) s = s * 60 + t[i]
    if (n == "syspolicyd" || n == "XprotectService" || n == "amfid" || n == "trustd" || n == "taskgated") c[n] += s * 1000 }
    END { printf "%d %d %d %d %d", c["syspolicyd"], c["XprotectService"], c["amfid"], c["trustd"], c["taskgated"] }'
}
checker_delta() {
  awk -v b="$1" -v a="$2" 'BEGIN { split(b, x, " "); split(a, y, " ")
    printf "syspolicyd_ms=%d xprotect_ms=%d amfid_ms=%d trustd_ms=%d taskgated_ms=%d", y[1]-x[1], y[2]-x[2], y[3]-x[3], y[4]-x[4], y[5]-x[5] }'
}

# app_exe APP: the name of APP's main executable (CFBundleExecutable), its process name in the unified log.
app_exe() {
  [[ -f "$1/Contents/Info.plist" ]] || return 0
  /usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$1/Contents/Info.plist" 2>/dev/null
}

# other_args_ok OTHER DMG SESSION ENGINES LATE: other= is an https DMG or zip, or an .app path, and takes no argument
# that drives cmux's own socket or sides.
other_args_ok() {
  [[ -n "$1" ]] || return 0
  [[ "$1" =~ ^https://[^[:space:]]+\.(dmg|zip)$ || ( "$1" == /*.app && -d "$1" ) ]] \
    || { echo "other= takes an https URL of a .dmg or .zip, or the absolute path of an .app" >&2; return 1; }
  [[ ! "$2" =~ ^(build|swap)$ && "$3" == small && -z "$4" && "$5" == 0 ]] \
    || { echo "other= takes no dmg=build|swap, session=stress3, engines= or late=" >&2; return 1; }
  [[ -z "$LR_FRONT" && -z "$LR_CASE" && "$LR_SNAPSHOT" == own && "${LR_KEYS:-0}" == 0 ]] \
    || { echo "other= takes no front=, case=, snapshot=unknown or keys=1 (they drive cmux's socket)" >&2; return 1; }
}

# floor_build OUT: floor=1's side, OUT/floor-src/HelloFloor.app (hello-floor-app.sh): the empty one-window AppKit app,
# launched as a plain app between the measured sides' launches, so the step's LR-OVER-FLOOR (launch-ready-summary.py)
# is cmux's finished_launching minus the floor's from one harness, one host, one run. Prints LR floor.
floor_build() {
  local out="$1"
  rm -rf "$out/floor-src" && mkdir -p "$out/floor-src" || return 1
  source "$out/hello-floor-app.sh" # the copy made before dmg=build checked out other commits
  hello_floor_app "$out/floor-src" "dev.cmux.measure.hellofloor.launchready" >"$out/floor-build.log" 2>&1 \
    || { echo "LR-FAIL floor app build failed"; cat "$out/floor-build.log"; return 1; }
  echo "LR floor HelloFloor.app $(stat -f %z "$out/floor-src/HelloFloor.app/Contents/MacOS/HelloFloor") bytes $(tail -1 "$out/floor-build.log")"
}

# other_fetch OUT OTHER: other='s app, copied to OUT/other-src/NAME.app: a DMG mounted and its .app copied, a zip
# unpacked, or a local .app copied. Prints LR other URL|PATH.
other_fetch() {
  local out="$1" other="$2" found=""
  rm -rf "$out/other-src" && mkdir -p "$out/other-src" "$out/other-unpack" || return 1
  echo "LR other $other"
  case "$other" in
    https://*.dmg)
      if declare -F measure_download_nightly_dmg >/dev/null 2>&1; then
        measure_download_nightly_dmg "$other" "$out/other.dmg" cmux-launch-ready/1 "LR" \
          || { echo "LR-FAIL other download failed"; return 1; }
      else
        curl -fsSL --proto '=https' --retry 3 --retry-all-errors -A cmux-launch-ready/1 -o "$out/other.dmg" "$other" \
          || { echo "LR-FAIL other download failed"; return 1; }
      fi
      mkdir -p "$out/mnt-other"
      hdiutil attach "$out/other.dmg" -nobrowse -readonly -mountpoint "$out/mnt-other" >/dev/null || { echo "LR-FAIL other attach failed"; return 1; }
      found="$(find "$out/mnt-other" -maxdepth 1 -name '*.app' | head -1)"
      [[ -z "$found" ]] || ditto "$found" "$out/other-src/$(basename "$found")" || found=""
      hdiutil detach "$out/mnt-other" >/dev/null || hdiutil detach -force "$out/mnt-other" >/dev/null ;;
    https://*.zip)
      curl -fsSL --proto '=https' --retry 3 --retry-all-errors -A cmux-launch-ready/1 -o "$out/other.zip" "$other" \
        || { echo "LR-FAIL other download failed"; return 1; }
      ditto -x -k "$out/other.zip" "$out/other-unpack" || { echo "LR-FAIL other unzip failed"; return 1; }
      found="$(find "$out/other-unpack" -maxdepth 2 -name '*.app' | head -1)"
      [[ -z "$found" ]] || ditto "$found" "$out/other-src/$(basename "$found")" || found="" ;;
    /*.app)
      found="$other"
      ditto "$found" "$out/other-src/$(basename "$found")" || found="" ;;
  esac
  [[ -n "$found" ]] || { echo "LR-FAIL other: no .app in $other"; return 1; }
}

# binary_paths APP: the binaries whose hard-link count, ctime and size LR-CHECKERS reports, one per line: the main
# executable (exe), the framework that holds the app's code behind a stub executable (fw: CmuxNextApp.framework, absent
# before it existed) and Chromium's framework (cef: large, on every build). A launch that changes a link count or
# ctime (a code-sign clone that hard-links the file) may be what makes the checkers scan it again next launch.
binary_paths() {
  local name
  name="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$1/Contents/Info.plist" 2>/dev/null)"
  printf '%s\n' "$1/Contents/MacOS/$name" "$1/Contents/Frameworks/CmuxNextApp.framework/CmuxNextApp" \
    "$1/Contents/Frameworks/Chromium Embedded Framework.framework/Chromium Embedded Framework"
}

# exe_stat APP: "links:ctime:bytes" of each binary_paths binary, space-separated, "none" for one the app lacks.
exe_stat() {
  local path
  while IFS= read -r path; do
    stat -L -f '%l:%c:%z' "$path" 2>/dev/null || echo none
  done < <(binary_paths "$1") | paste -sd ' ' -
}

# exe_delta BEFORE AFTER: exe_stat's two readings as "exe=B->A fw=B->A cef=B->A".
exe_delta() {
  awk -v b="$1" -v a="$2" 'BEGIN { split(b, x, " "); split(a, y, " "); split("exe fw cef", n, " ")
    for (i = 1; i <= 3; i++) printf "%s%s=%s->%s", (i > 1 ? " " : ""), n[i], x[i], y[i] }'
}

# second_links OUT SIDE LABEL APP: for each binary with more than one link, the other paths of its inode under the
# per-user temporary folders and the run's own directory (where a code-sign clone would be), 60 s at most each (perl's
# alarm: macOS has no timeout):
#   LR-LINK SIDE LABEL exe|fw|cef inode=N links=L other=PATH[,PATH] (or other=not-found)
second_links() {
  local out="$1" side="$2" label="$3" app="$4" path inode links other i=0 names=(exe fw cef)
  while IFS= read -r path; do
    i=$((i + 1))
    read -r inode links < <(stat -L -f '%i %l' "$path" 2>/dev/null) || continue
    [[ "${links:-1}" -gt 1 ]] || continue
    other="$(/usr/bin/perl -e '$t=shift; defined($p=fork) or die qq(fork $!); if(!$p){setpgrp; exec @ARGV or die qq(exec $ARGV[0]: $!)} $SIG{$_}=sub{kill KILL=>-$p,$p; exit 142} for qw(ALRM INT TERM HUP); alarm $t; waitpid $p,0; exit($?&127 ? 128+($?&127) : $?>>8)' 60 find /private/var/folders "$out" -xdev -inum "$inode" 2>/dev/null \
      | grep -vxF "$(/usr/bin/perl -MCwd -e 'print Cwd::abs_path(shift)' "$path")" | head -3 | paste -sd , -)"
    echo "LR-LINK $side $label ${names[$((i - 1))]} inode=$inode links=$links other=${other:-not-found}"
  done < <(binary_paths "$app")
}

# probe OUT SIDE LABEL SETTLE_S PROFILE: one launch of SIDE's copy with SIDE's home, in the console session; with
# PROFILE 1 under an all-processes Time Profiler recording.
probe() {
  local out="$1" side="$2" label="$3" settle="$4" profile="$5" app line load recorder="" trace cross checkers exe
  trace="$out/$side-$label.trace" # its own line: bash 3.2 expands a `local` line's words before it assigns any
  app="$(find "$out/$side" -maxdepth 1 -name '*.app' | head -1)"
  mkdir -p "$out/home-$side" && chmod 0777 "$out/home-$side"
  if [[ "${machines:-0}" != 0 && "$label" != prime ]]; then
    # As the console user, as the app: it saves the snapshot owner-only (folder 0700, file 0600).
    GITHUB_WORKSPACE="$PWD" scripts/ci/frame-pacing/console-session.sh python3 -I "$out/machines.py" "$out/home-$side" "$machines" \
      | sed "s/^LR-MACHINES /LR-MACHINES $side $label /"
    [[ "${PIPESTATUS[0]}" == 0 ]] || { echo "LR-FAIL $side $label no sidebar snapshot to seed machines into"; return 1; }
  fi
  quiesce "$app" "$side" "$label"
  # state=bare: the launch finds no daemon (the ones the last launch kept end first, as daemon=cold ends them: a kept
  # daemon survived the emptied home, and the next launch's ensure found it, so it never showed Home's first page), an
  # empty home (launch-ready.swift makes its folders again) and empty defaults (no defaults.plist, so the load leaves
  # the side's domain clear). Only this run's own copy's processes and home.
  if [[ "$LR_STATE" == bare ]]; then
    cold_daemon "$out" "$side" "$label" | sed 's/^LR-COLD /LR-BARE-STOP /'
    rm -rf "$out/home-$side/h" "$out/home-$side/t" "$out/home-$side/defaults.plist"
  fi
  side_defaults "$out" load "$app" "$out/home-$side/defaults.plist" \
    || { echo "LR-FAIL $side $label defaults not loaded"; return 1; }
  # daemon=cold: a measured launch finds no daemon running.
  if [[ "$label" == run* && "${LR_DAEMON:-warm}" == cold ]]; then
    cold_daemon "$out" "$side" "$label" || return 1
  fi
  [[ "${LR_GUEST:-0}" == 1 ]] || wait_load "$side" "$label" # guest=1: the caller gates load (and idle) itself
  load="$(load_1m)"
  if [[ "$profile" == 1 ]]; then
    local log_from
    log_from=$(($(wc -c <"$out/xctrace.log" 2>/dev/null || echo 0) + 1))
    xcrun xctrace record --template 'Time Profiler' --all-processes --time-limit 15s --output "$trace" --no-prompt \
      >>"$out/xctrace.log" 2>&1 &
    recorder=$!
    # Until this recorder says it is recording ("Starting recording"), 30 s; or it exited (no profile, said below).
    for _ in $(seq 1 300); do
      tail -c "+$log_from" "$out/xctrace.log" 2>/dev/null | grep -q 'Starting recording' && break
      kill -0 "$recorder" 2>/dev/null || break
      sleep 0.1
    done
    tail -c "+$log_from" "$out/xctrace.log" 2>/dev/null | grep -q 'Starting recording' \
      || echo "LR-PROFILE $side $label xctrace did not report recording within 30 s"
  fi
  if [[ "$side" == late && "$label" == run* ]]; then
    sleep "$(awk -v ms="${LR_LATE:-0}" 'BEGIN { printf "%.3f", ms / 1000 }')" # late=MS, just before the open request
  fi
  local applog="" logger=""
  if [[ "$side" == other ]]; then
    applog="$out/$side-$label.applog.ndjson"
    log stream --style ndjson --level info --predicate "process == \"$(app_exe "$app")\"" >"$applog" 2>>"$out/applog.err" &
    logger=$!
    sleep 1 # log stream's own start, before the open request (a measurement script, not runtime code)
  fi
  checkers="$(checker_cpu)" exe="$(exe_stat "$app")"
  line="$(GITHUB_WORKSPACE="$PWD" scripts/ci/frame-pacing/console-session.sh "$out/launch-ready" "$app" "$out/home-$side" "$label" "$settle" "$LR_SOCKETS/$side.sock" \
    $(probe_mode "$label" "$side") $([[ "$LR_LAYOUT" != 0 ]] && echo layout) $([[ "$LR_LAYOUT" == movequit ]] && echo movequit) \
    $([[ "$LR_TYPE" == 1 ]] && echo type) $([[ "${LR_RECORD:-0}" == 1 && "$label" == run* ]] && echo record) $([[ "${LR_GUEST:-0}" == 1 ]] && echo guest) 2>>"$out/probe.log" | grep '^LR-RUN ')"
  checkers="$(checker_delta "$checkers" "$(checker_cpu)") $(exe_delta "$exe" "$(exe_stat "$app")")"
  [[ "$label" != run1 ]] || second_links "$out" "$side" "$label" "$app"
  # Every launch snapshot path the launch left must be in its own home: one in the other side's means it read that.
  # Unsaved defaults fail the same way, and the stale copy goes: the side's next launch starts empty, not from it.
  if side_defaults "$out" save "$app" "$out/home-$side/defaults.plist"; then
    cross="$(python3 -I "$out/defaults.py" check "$out/home-$side/defaults.plist" "$out/home-$side/")"
  else
    rm -f "$out/home-$side/defaults.plist"
    cross='{"defaults_not_saved": true}'
  fi
  if [[ -n "$recorder" ]]; then
    kill -INT "$recorder" 2>/dev/null; wait "$recorder" 2>/dev/null
  fi
  if [[ -n "$logger" ]]; then
    sleep 1 # the last messages the app logged before its quit reach the stream
    kill -INT "$logger" 2>/dev/null; wait "$logger" 2>/dev/null
  fi
  [[ -n "$line" ]] || { echo "LR-RUN $side $label no result"; return 1; }
  if [[ -n "$applog" ]]; then
    local withlog
    withlog="$(python3 -I "$out/applog.py" "$applog" "${line#LR-RUN }" 2>>"$out/applog.err")" && [[ -n "$withlog" ]] && line="LR-RUN $withlog"
  fi
  # Chromium's start and keychain outcome from this process's own log.
  local require_keychain=0
  if [[ -n "${LR_KEYCHAIN:-}" && "$label" == run* ]]; then require_keychain=1; fi
  if [[ "$require_keychain" == 1 || ( -n "$engines" && -f "$out/home-$side/cmux-next.json" ) ]]; then
    local withcef
    withcef="$(echo "${line#LR-RUN }" | python3 -I "$out/cef.py" 2>>"$out/cef.log")" && [[ -n "$withcef" ]] && line="LR-RUN $withcef"
  fi
  echo "$line" | sed "s/^LR-RUN /LR-RUN $side /"
  echo "LR-LOAD $side $label load_1m=$load"
  echo "LR-CHECKERS $side $label $checkers"
  echo "${line#LR-RUN }" | python3 -I -c 'import json,sys; r=json.load(sys.stdin); r["side"]=sys.argv[1]; r["load_1m"]=float(sys.argv[2]) if sys.argv[2] else None; r.update({"cross_arm": json.loads(sys.argv[3])} if sys.argv[3] else {}); print(json.dumps(r))' "$side" "$load" "$cross" >>"$out/runs.jsonl"
  if [[ -n "$recorder" && -d "$trace" ]]; then
    python3 -I "$out/profile.py" "$trace" "${line#LR-RUN }" "$side" 2>>"$out/xctrace.log" || echo "LR-PROFILE $side no profile (xctrace.log)"
  fi
  [[ -z "$cross" ]] || { echo "LR-CROSS-ARM $side $label $cross"; return 1; }
  if [[ "$require_keychain" == 1 ]] && ! python3 -I -c 'import json,sys; r=json.load(sys.stdin); sys.exit(not (r.get("cef_started") and r.get("cef_keychain_outcome") == "ownItemExists"))' <<<"${line#LR-RUN }"; then
    echo "LR-FAIL $side $label no warm real-keychain receipt (expected CEF ready and ownItemExists)"
    return 1
  fi
  [[ "$line" != *'"error"'* ]]
}

keychain_args_ok() {
  [[ -n "${LR_KEYCHAIN:-}" ]] || return 0
  [[ "$1" == build && "$2" == same && "$3" == 0 && "$4" == 0 && "$LR_STATE" == kept && -z "$LR_CASE" && "$LR_FRONT" == chat && "$LR_SNAPSHOT" == own && "$LR_LAYOUT" != movequit ]] \
    || { echo "keychain=real takes dmg=build front=chat with a kept home and the same app copy per arm" >&2; return 1; }
}

# The keychain belongs to the same Aqua user and HOME/CFFIXED_USER_HOME that launch-ready.swift uses.
keychain_command() {
  local out="$1" side="$2" action="$3"
  shift 3
  GITHUB_WORKSPACE="$PWD" scripts/ci/frame-pacing/console-session.sh python3 -I "$out/cef.py" "$action" "$out/home-$side/h" "$@"
}

# probe_mode LABEL [SIDE]: the probe's last argument. The other side (other=) is plain: not cmux. keys=1 types into a measured launch (runN: keys) and opens no terminal;
# else state=bare opens one (shell).
probe_mode() {
  if [[ "${2:-}" == other || "${2:-}" == floor ]]; then
    echo plain
  elif [[ "${LR_KEYS:-0}" == 1 ]]; then
    if [[ "$1" == run* ]]; then echo keys; fi
  elif [[ "$LR_STATE" == bare ]]; then
    echo shell
  fi
}

# seed OUT SIDE: one more launch of SIDE's copy with SIDE's home, in which launch-ready-seed.py makes the stress3
# session and quits with Keep Sessions. The probe ends when the app does; its 600 s settle is only a backstop.
seed() {
  local out="$1" side="$2" launch status probed
  local seed_args=(--windows "${LR_WINDOWS:-3}" --front "${LR_FRONT:-home}") # front=tab: the last workspace's tab
  if [[ -n "${LR_WORKSPACES:-}" ]]; then seed_args+=(--total-workspaces "$LR_WORKSPACES"); fi
  rm -f "$LR_SOCKETS/$side.sock" # the priming launch's: the seed waits for this launch's own socket
  probe "$out" "$side" seed 600 0 >"$out/seed-$side.probe" &
  launch=$!
  GITHUB_WORKSPACE="$PWD" scripts/ci/frame-pacing/console-session.sh python3 -I "$out/seed.py" "$LR_SOCKETS/$side.sock" \
    "${seed_args[@]}" --front-out "$out/seed-$side.front.json" 2>>"$out/seed.log" | sed "s/^LR-SEED /LR-SEED $side /"
  status=${PIPESTATUS[0]}
  wait "$launch"; probed=$?
  cat "$out/seed-$side.probe"
  [[ "$status" == 0 && "$probed" == 0 ]]
}

# quiesce APP SIDE LABEL: before a launch, wait until no process of APP's previous run is left (the app and its
# Chromium helpers: anything running from APP/Contents/MacOS or APP/Contents/Frameworks), at most 60 s, then 2 s
# more. The probe returns once the app's own pid exits; without this wait the next launch started while that copy's
# helpers were still tearing down, and every number counted it. The daemons in Contents/Resources/bin are left
# alone: a quit keeps them by design, so a person's relaunch finds them running too. Prints LR-SETTLE.
quiesce() {
  local app="$1" side="$2" label="$3" started now left waited
  started="$(python3 -I -c 'import time; print(int(time.time() * 1000))')"
  while :; do
    left="$(quiesce_left "$app")"
    now="$(python3 -I -c 'import time; print(int(time.time() * 1000))')"
    waited=$((now - started))
    [[ "$left" == 0 || "$waited" -ge 60000 ]] && break
    sleep 0.1
  done
  sleep 2  # sleep-ok: the bench's fixed cool-down between launches, the same on both sides (reported as settle_s=2)
  echo "LR-SETTLE $side $label waited_ms=$waited left=$left settle_s=2"
}

# side_defaults load|save APP PLIST: each side keeps its own app defaults. Both sides share one bundle id, and
# cfprefsd keeps an app's defaults in the console user's real ~/Library/Preferences whatever HOME and
# CFFIXED_USER_HOME say, so cmuxNext.launchSnapshotPath.<session> pointed each launch at the launch snapshot the
# other side wrote last: head's first launch adopted base's Home, then made a workspace of its own, and every
# prerun=60 relaunch of either side opened what the other side had left (cmux#44204's A/B). load clears the
# bundle's defaults (failing unless they read back empty) and imports PLIST when the side has one; save exports them
# to PLIST. Through OUT/defaults.py (launch-ready-defaults.py, on DefaultsAside), as the app's user.
side_defaults() {
  local out="$1" verb="$2" app="$3" plist="$4" bundle
  bundle="$(plutil -extract CFBundleIdentifier raw -o - "$app/Contents/Info.plist")" || return 1
  GITHUB_WORKSPACE="$PWD" scripts/ci/frame-pacing/console-session.sh python3 -I "$out/defaults.py" "$verb" "$bundle" "$plist"
}

# defaults_aside OUT APP: the first time a run meets APP's bundle id, the account's defaults for it are set aside (a
# copy a killed run left is put back first). defaults_restore OUT, at exit, puts each one back.
defaults_aside() {
  local out="$1" bundle
  bundle="$(plutil -extract CFBundleIdentifier raw -o - "$2/Contents/Info.plist")" || return 1
  case " $LR_ASIDE " in *" $bundle "*) return 0 ;; esac
  GITHUB_WORKSPACE="$PWD" scripts/ci/frame-pacing/console-session.sh python3 -I "$out/defaults.py" aside "$bundle" || return 1
  LR_ASIDE="$LR_ASIDE $bundle"
}

# Any domain not put back fails the step (the trap exits 4); its copy stays beside the lock for the next run.
defaults_restore() {
  local out="$1" bundle failed=0
  for bundle in $LR_ASIDE; do
    GITHUB_WORKSPACE="$PWD" scripts/ci/frame-pacing/console-session.sh python3 -I "$out/defaults.py" restore "$bundle" \
      || { echo "LR-FAIL $bundle defaults not put back: they stay set aside for the next run to put back"; failed=1; }
  done
  return "$failed"
}

# fresh_copy OUT SIDE N: SIDE's copy deleted, once its processes are gone, and copied again from the DMG's.
fresh_copy() {
  local out="$1" side="$2" app name
  app="$(find "$out/$side" -maxdepth 1 -name '*.app' | head -1)"
  name="$(basename "$(find "$out/$side-dmg" -maxdepth 1 -name '*.app' | head -1)")" # case=update: the old copy's may differ
  quiesce "$app" "$side" "copy$3" >/dev/null
  rm -rf "$app" && ditto "$out/$side-dmg/$name" "$out/$side/$name"
}

# old_copy OUT SIDE: case=update's old copy: SIDE's copy replaced, once its processes are gone, by base's (from
# base-dmg) at the same folder, so the next launch runs the old build with SIDE's home, as before an update in place.
old_copy() {
  local out="$1" side="$2" app old
  app="$(find "$out/$side" -maxdepth 1 -name '*.app' | head -1)"
  old="$(find "$out/base-dmg" -maxdepth 1 -name '*.app' | head -1)"
  [[ -n "$old" ]] || { echo "LR-FAIL $side case=update has no old copy"; return 1; }
  if [[ -n "$app" ]]; then quiesce "$app" "$side" old >/dev/null && rm -rf "$app"; fi
  ditto "$old" "$out/$side/$(basename "$old")"
}

# front_prime OUT SIDE: front=home|tab's priming launch. launch-ready-seed.py --front makes one workspace (a terminal
# in front) and, for home, shows Home, without quitting; the probe reads that front at its quit, and every measured
# launch is judged against it (launch-ready-summary.py). The 20 s settle leaves the seed its time after the window.
front_prime() {
  local out="$1" side="$2" launch status probed
  rm -f "$LR_SOCKETS/$side.sock"
  probe "$out" "$side" prime 20 0 >"$out/prime-$side.probe" &
  launch=$!
  GITHUB_WORKSPACE="$PWD" scripts/ci/frame-pacing/console-session.sh python3 -I "$out/seed.py" "$LR_SOCKETS/$side.sock" \
    --windows 1 --workspaces 1 --front "$LR_FRONT" --stay 2>>"$out/seed.log" | sed "s/^LR-SEED /LR-FRONT $side /"
  status=${PIPESTATUS[0]}
  wait "$launch"; probed=$?
  cat "$out/prime-$side.probe"
  [[ "$status" == 0 && "$probed" == 0 ]]
}

# cold_daemon OUT SIDE LABEL: daemon=cold: every process still running from SIDE's copy (the daemons a quit keeps)
# ends, TERM then KILL after 10 s, as a reboot ends them. Prints LR-COLD. Only this run's copy: the path reaches awk
# through ENVIRON, as in quiesce_left.
cold_daemon() {
  local out="$1" side="$2" pids n=0
  end_left "$out/$side/"; pids="$LR_LEFT"
  if [[ -n "$pids" ]]; then
    n="$(echo "$pids" | wc -l | tr -d ' ')"
    for _ in $(seq 100); do ps -p "$(echo $pids | tr ' ' ,)" >/dev/null || break; sleep 0.1; done
    end_left "$out/$side/" KILL
  fi
  echo "LR-COLD $side $3 stopped=$n"
}

# end_left DIR [SIG]: SIG (TERM by default) to every process started from DIR, one of this run's copies, and nothing
# else; the path reaches awk through ENVIRON, as in quiesce_left. LR_LEFT holds the pids it signalled. The one kill in
# this script (the fleet rule lint allowlists one): a lookup by this run's own path, not by a name.
end_left() {
  LR_LEFT="$(ps -axo pid=,command= | LR_DIR="$1" awk 'index($0, ENVIRON["LR_DIR"]) { print $1 }')"
  if [[ -n "$LR_LEFT" ]]; then kill -"${2:-TERM}" $LR_LEFT 2>/dev/null; fi
  return 0
}

# unknown_seed OUT SIDE: snapshot=unknown's state. The priming launch left a tab in front of workspace KEY (its row's
# front). Its launch snapshot file (the defaults' cmuxNext.launchSnapshotPath.<session>) and SIDE's defaults plist are
# kept beside the home; one more launch (label forget) closes KEY through the control socket and stays up until the
# probe quits it; then unknown_restore puts the kept files back: the snapshot names KEY, with the same session and
# registry id, and the daemon no longer has it. As the console user: the app saves the snapshot owner-only.
unknown_seed() {
  local out="$1" side="$2" key snap launch status probed
  key="$(python3 -I -c 'import json, sys
rows = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
print(next(((r.get("front") or {}).get("workspace") or "" for r in reversed(rows) if r["side"] == sys.argv[2] and r["label"] == "prime"), ""))' \
    "$out/runs.jsonl" "$side")"
  snap="$(launch_snapshot_path "$out/home-$side/defaults.plist")"
  [[ -n "$key" && -n "$snap" ]] || { echo "LR-FAIL $side snapshot=unknown: no front workspace ($key) or launch snapshot ($snap)"; return 1; }
  GITHUB_WORKSPACE="$PWD" scripts/ci/frame-pacing/console-session.sh /bin/cp -p "$snap" "$out/home-$side/unknown-snapshot.keep" || return 1
  cp -p "$out/home-$side/defaults.plist" "$out/home-$side/unknown-defaults.keep" || return 1
  printf '%s\n' "$snap" >"$out/home-$side/unknown-snapshot.path"
  rm -f "$LR_SOCKETS/$side.sock"
  probe "$out" "$side" forget 20 0 >"$out/forget-$side.probe" &
  launch=$!
  GITHUB_WORKSPACE="$PWD" scripts/ci/frame-pacing/console-session.sh python3 -I "$out/seed.py" "$LR_SOCKETS/$side.sock" \
    --close-workspace "$key" --stay 2>>"$out/seed.log" | sed "s/^LR-SEED /LR-UNKNOWN $side /"
  status=${PIPESTATUS[0]}
  wait "$launch"; probed=$?
  cat "$out/forget-$side.probe"
  unknown_restore "$out" "$side" && [[ "$status" == 0 && "$probed" == 0 ]]
}

# unknown_restore OUT SIDE: puts unknown_seed's kept launch snapshot and defaults back, before each measured launch.
unknown_restore() {
  local out="$1" side="$2" snap
  snap="$(cat "$out/home-$side/unknown-snapshot.path" 2>/dev/null)"
  [[ -n "$snap" ]] || { echo "LR-FAIL $side snapshot=unknown has no kept snapshot"; return 1; }
  GITHUB_WORKSPACE="$PWD" scripts/ci/frame-pacing/console-session.sh /bin/cp -p "$out/home-$side/unknown-snapshot.keep" "$snap" \
    && cp -p "$out/home-$side/unknown-defaults.keep" "$out/home-$side/defaults.plist"
}

# launch_snapshot_path PLIST: the value of the defaults plist's cmuxNext.launchSnapshotPath.<session> key, or nothing.
launch_snapshot_path() {
  python3 -I -c 'import plistlib, sys
try:
    data = plistlib.load(open(sys.argv[1], "rb"))
except (OSError, ValueError):
    data = {}
print(next((v for k, v in data.items() if k.startswith("cmuxNext.launchSnapshotPath.") and isinstance(v, str)), ""))' "$1"
}

# guest_args_ok DMG COPY LATE ENGINES PROFILE: guest=1 (LR_GUEST) takes one DMG copy per side that it can rename before
# anything reads it, and nothing that would make another copy, record every process on the person's Mac or build there.
guest_args_ok() {
  [[ "${LR_GUEST:-0}" == 1 ]] || return 0
  if [[ "$1" == build || "$1" == swap ]]; then echo "guest=1 takes a DMG (dmg=nightly or a URL), not dmg=$1: no build runs on a person's Mac" >&2; return 1; fi
  if [[ "$LR_CASE" == update || "$2" == fresh ]]; then echo "guest=1 takes no case=update or copy=fresh: each copy from the DMG would keep the NIGHTLY's bundle id" >&2; return 1; fi
  if [[ "$3" != 0 || -n "$4" ]]; then echo "guest=1 takes no late= or engines=: one side, one renamed copy" >&2; return 1; fi
  if [[ "$5" == 1 ]]; then echo "guest=1 takes no profile=1: an all-processes recording of a person's Mac" >&2; return 1; fi
  if [[ "$LR_STATE" == bare ]]; then echo "guest=1 takes no state=bare or state=fresh: a window that never takes focus never becomes key, so Home never marks window_usable and no terminal opens" >&2; return 1; fi
  if [[ "${LR_KEYS:-0}" == 1 ]]; then echo "guest=1 takes no keys=1: it posts key events to a window that never becomes key (type=1 types inside the app and is fine)" >&2; return 1; fi
  return 0
}

# guest_copy OUT SIDE APP: guest=1's copy made its own app: CFBundleIdentifier <id>.launch-ready (so cfprefsd's domain,
# the one defaults_aside and side_defaults clear and fill, is not the person's running NIGHTLY's), no URL schemes,
# document types, exported types or services (LaunchServices could hand the person's cmux links to it), and an ad hoc
# signature with no entitlements (the edited Info.plist breaks the Developer ID seal; a restricted entitlement would
# not launch ad hoc). Prints LR-GUEST.
guest_copy() {
  local out="$1" side="$2" app="$3" info="$3/Contents/Info.plist" id key
  id="$(plutil -extract CFBundleIdentifier raw -o - "$info")" || return 1
  [[ "$id" == *.launch-ready ]] || id="$id.launch-ready"
  plutil -replace CFBundleIdentifier -string "$id" "$info" || return 1
  plutil -replace CrProductDirName -string "$id/Chromium" "$info" || return 1
  for key in CFBundleURLTypes CFBundleDocumentTypes UTExportedTypeDeclarations NSServices; do
    plutil -remove "$key" "$info" 2>/dev/null || true # absent is fine
  done
  codesign --force --deep --sign - "$app" >>"$out/guest.log" 2>&1 || { echo "LR-FAIL $side guest copy not re-signed (guest.log)"; return 1; }
  LR_GUEST_APPS="${LR_GUEST_APPS:-}$app"$'\n'
  echo "LR-GUEST $side bundle=$id signed=adhoc"
}

# guest_forget: at exit, each guest copy unregistered from LaunchServices, so no record of it outlives the run.
guest_forget() {
  local lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister app
  [[ -n "${LR_GUEST_APPS:-}" && -x "$lsregister" ]] || return 0
  while IFS= read -r app; do
    [[ -z "$app" ]] || "$lsregister" -u "$app" >/dev/null 2>&1 || true
  done < <(printf '%s\n' "$LR_GUEST_APPS")
  return 0
}

# case_args_ok BASE SESSION: the restore case arguments (LR_STATE, LR_CASE, LR_DAEMON, LR_SNAPSHOT, LR_FRONT) and
# LR_KEYS combine.
case_args_ok() {
  if [[ "$LR_STATE" == bare && ( -n "$LR_CASE" || "$LR_DAEMON" == cold || "$LR_SNAPSHOT" != own || -n "$LR_FRONT" ) ]]; then
    echo "state=fresh (bare) has no saved state: it takes no case=, daemon=cold, snapshot= or front=" >&2; return 1
  fi
  [[ "$LR_CASE" != update || -n "$1" ]] || { echo "case=update needs base= (the old copy), with dmg=build" >&2; return 1; }
  [[ "$LR_SNAPSHOT" != unknown || ( "$LR_FRONT" != home && "$2" == small ) ]] \
    || { echo "snapshot=unknown closes the front tab's workspace: it takes no front=home or session=$2" >&2; return 1; }
  # keys=1 types into Home's box from the window on; front=tab's launch reopens a terminal, which takes the keys and
  # runs them as a command at Return, and front=chat's reopens a chat, whose composer takes them. front=home and the
  # default front are Home's: no conflict (the priming launch, where front= seeds, types nothing).
  [[ "${LR_KEYS:-0}" != 1 || ( "$LR_FRONT" != tab && "$LR_FRONT" != chat ) ]] \
    || { echo "keys=1 types into Home: it takes no front=tab or front=chat (a terminal or chat in front would take the keys)" >&2; return 1; }
  return 0
}

# quiesce_left APP: how many processes run from APP/Contents/MacOS or APP/Contents/Frameworks. The paths reach awk
# through its environment (in its arguments, awk would match its own command line), so the prefix goes on awk: on
# ps, awk read empty strings, macOS awk's index($0, "") matched every line, and each launch waited the full 60 s.
quiesce_left() {
  ps -axo command= | LR_MACOS="$1/Contents/MacOS/" LR_FRAMEWORKS="$1/Contents/Frameworks/" \
    awk 'index($0, ENVIRON["LR_MACOS"]) || index($0, ENVIRON["LR_FRAMEWORKS"]) { n++ } END { print n + 0 }'
}

# wait_load SIDE LABEL: a launch starts only once the 1-minute load is under LR_LOAD_MAX (default 8), as
# launch-premain's pairs do. The step's own two builds leave the load at 12-21 for the first pairs, so without this
# every such step came back NOT VALID. At most LR_LOAD_WAIT_S (default 600) seconds; past that the launch runs and its
# row carries the load, as before. LR-LOAD-WAIT says how long it waited whenever it waited.
wait_load() {
  local max="${LR_LOAD_MAX:-8}" limit="${LR_LOAD_WAIT_S:-600}" waited=0 l
  while l="$(load_1m)"; [[ -n "$l" ]] && ! awk -v l="$l" -v m="$max" 'BEGIN { exit !(l < m) }'; do
    if (( waited >= limit )); then
      echo "LR-LOAD-WAIT $1 $2 waited_s=$waited load_1m=$l still over $max"
      return 0
    fi
    sleep 5 # the Mac's own load average settling (a measurement script, not runtime code)
    waited=$((waited + 5))
  done
  if (( waited > 0 )); then echo "LR-LOAD-WAIT $1 $2 waited_s=$waited load_1m=$l"; fi
  return 0
}

# load_1m: the Mac's 1-minute load average (`sysctl -n vm.loadavg` prints "{ 1.92 2.10 2.31 }"), empty if unread.
load_1m() {
  sysctl -n vm.loadavg 2>/dev/null | awk '{ print $2 }'
}

# Sourced (tests/launch-ready-quiesce.test.sh, tests/launch-ready-defaults.test.sh, tests/launch-ready-keys.test.sh), it
# only defines its functions.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; exit $?; fi
