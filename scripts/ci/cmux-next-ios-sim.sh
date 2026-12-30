#!/usr/bin/env bash
# cmux-next-ios on an iOS simulator, as a fleet step of class `simulator`
# (the M4 Pro minis that advertise the `simulator` label; never the M6 perf
# hosts). Agents cannot build cmux-next-ios on their own Mac (fleet guard) and
# the fleet's `build ios` target builds the classic app, so this is the route
# for the new app:
#
#   cmux-ci run --class simulator --script scripts/ci/cmux-next-ios-sim.sh --ref SHA \
#     --arg MODE --artifact artifacts/ios-sim/evidence.zip
#
# Add `--sim-features none` (or the features the step needs, e.g. push,storekit) to a `test` or
# `shots` step that needs no photo picker, voice, document picker or App Intents: it gets a slim
# simulator (about 1/5 of a stock one's memory), from the warm pool when one is booted (leased in
# under a second, 2026-11-25), so more steps fit per Mac and they start sooner. Only `build` is slim
# by default. BrowserOpenDefaultUITests and WelcomeGlideUITests pass slim with `none`.
#
# Any MODE that boots a simulator also takes, as further `--arg`s (see "The simulator's options"
# below): device=NAME (an iPhone type other than the default, e.g. --arg device=iPhone,16e or
# --arg device=iPhone,17,Pro,Max; commas stand for spaces; an unknown type exits 3 with the list;
# device=ipad-13 is App Review's 13-inch iPad and device=ipad-air-11 its iPad Air 11-inch (M3), both native)
# and reducemotion=1 (Reduce Motion on, read back in the simulator and in SUMMARY.md).
# Through the fleet controller (hq build-fleet/cmd/controller/ios_next_sim_step.go), until its
# change for these lands, they pass only after `shots` with at least one real scene, e.g.
#   --arg shots --arg device=iPhone,16e --arg reducemotion=1 --arg settings=-cmux-mobile-tab,settings
# The controller's argument pattern has no spaces or parentheses: a name with parentheses goes in
# its identifier form (device=iPhone-SE-3rd-generation).
#
# MODE:
#   release-build
#           CmuxMobileLinkFFI.xcframework, xcodegen, and an unsigned Release app
#           for generic iOS Simulator, without injected DEBUG or demo conditions.
#           Compile only: no simulator runtime, install, launch or publication.
#           Takes no further arguments but sign=adhoc; retains build logs and evidence.zip.
#   release-build sign=adhoc
#           The same Release app signed ad hoc (CODE_SIGN_IDENTITY=-), so the linker
#           embeds project.yml's simulator entitlements (App/CmuxMobileApp-Simulator.entitlements:
#           keychain and app groups). An unsigned app has none, and in a simulator its keychain
#           writes fail (errSecMissingEntitlement, -34018): the sign-in and the phone's pairing
#           identity are never kept, so every pairing ask is refused. An always-on simulator rig
#           installs this one.
#   ui-build config=debug|demo
#           Build once, test on many hosts (Leo, 2026-11-27: "potentially the build/test
#           dichotomy that xcode sometimes have too"): CmuxMobileLinkFFI.xcframework, xcodegen
#           and `xcodebuild build-for-testing` of CmuxMobileApp and its UI tests in that
#           configuration, for generic iOS Simulator, the same build a `test ui=` step makes
#           beside its Demo build. No simulator. evidence.zip holds ui-products.tar.gz
#           (Build/Products with its .xctestrun) and ui-build.json; a `test ui=... products=JOB`
#           step on any host runs those products with no build of its own (below).
#   build   CmuxMobileLinkFFI.xcframework, xcodegen, and the app for the
#           simulator (Demo: optimized, with the DEBUG developer surface); then
#           boot one iPhone, install, launch, screenshot.
#   test    build, plus CmuxMobileKit's tests on that iPhone (build-for-testing, then
#           test-without-building, each timed in the summary).
#           Optional arguments after it (each one `--arg`; the controller's
#           argument pattern has no spaces, so lists are comma-separated):
#             wire=RTT_MS:BYTES_PER_SECOND   the chat-speed live tests
#               (ChatLongTurnMiddleLiveTests) read over this link in place of
#               their own, e.g. wire=55:2500000 (a phone's measured round trip)
#             only=TARGET/SUITE[,TARGET/SUITE...]   run only those kit tests
#               (-only-testing), e.g. only=CmuxMobileLiveTests/LinkRecoveryTests
#               (only= naming ResumeMatrixBenchTests or ResumeStagesBenchTests turns it on)
#               (a suite, or TARGET/SUITE/test for an XCTest method).
#               A filter naming TickHarnessCellsTests also sets
#               CMUX_TICK_HARNESS=1, the suite's opt-in (it allocates and
#               runs for seconds, so the kit's full run skips it)
#             ui=SUITE[,SUITE...]   also run those CmuxMobileAppUITests suites
#               against the app in config= (below); with ui= and no only=, the kit run is skipped.
#               A suite named *ColdUITests or *ColdLiveUITests runs each of its test*Cold methods
#               on a freshly booted iPhone, CMUX_LAUNCH_COLD_RUNS (10) times
#               (LaunchTTIColdUITests); LAUNCHTTI lines go to launch-tti.jsonl.
#             coldruns=N   runs of each cold suite's tests, one fresh boot each (1-30;
#               default CMUX_LAUNCH_COLD_RUNS or 10), e.g. ReadFirstColdUITests
#               LaunchColdLiveUITests also accepts repeatable net=lte|lossy-3|off
#               and runs against the paired live daemon (the duress link knob shapes
#               replay delivery when duress= is enabled).
#             duress=SPEC   run the UI suites under the offline duress simulator
#               (cmux-next-ios/design/duress-sim.md): cmux-duress (cmux-tui Rust) expands a
#               recorded Claude Code PTY stream and chat-sim's recorded chat into replay files
#               on this host, and the simulator's global defaults point the app at them
#               (CmuxMobileDuress), so every bench runs under that load unchanged. SPEC is
#               PRESET[,knob=value...] (presets idle, duress, heavy; `cmux-duress presets`),
#               or off (no duress). Repeat it (duress=off --arg duress=heavy) to run the
#               same suites once per SPEC on one simulator after one build: the before
#               and after of the same harness, each run's logs under ui-duress-SLUG*
#               and its resolved knobs (duress.json) under duress/SLUG/.
#             config=debug|demo   the configuration the UI tests' app is built in.
#               Default: demo (optimized -O, with the DEBUG developer surface, mock
#               sign-in and demo drivers) when every ui= suite is a LaunchTTI* suite,
#               so launch timings are of an optimized app as every shipped build is;
#               debug otherwise. A -Onone Debug app with its debug dylib launches
#               far slower than anything a person installs, so its launch numbers
#               measure the build, not the app.
#             products=JOB   run the ui= suites on the products of the done ui-build step JOB
#               (24 hex; the same commit and config=, which is required), passed by the fleet
#               worker as the input ui-products (CMUX_CI_UI_PRODUCTS, the build's evidence.zip):
#               `xcodebuild test-without-building -xctestrun` on this host's iPhone, no FFI,
#               xcodegen or app build. The ordinary isolated launch check still runs. Only warm ui= suites (no only=,
#               cold suites, duress=, net= or profile). The controller pins the input to JOB.
#             video   record the UI tests' iPhone screen (simctl recordVideo)
#               to ui-video.mp4: before/after videos of a change; with ffmpeg
#               on the host (Homebrew), transcode to ui-video-small.mp4: 15 fps
#               (CMUX_IOS_SIM_VIDEO_SMALL_FPS), 540 wide, H.264 via hardware
#               h264_videotoolbox on macOS (CMUX_IOS_SIM_VIDEO_ENCODER=auto|
#               h264_videotoolbox|libx264, CMUX_IOS_SIM_VIDEO_SMALL_VT_Q=35,
#               with automatic fallback to libx264 CRF 30), no audio, small
#               enough for PR media (lane-gh media takes at most 25 MiB,
#               bounded by CMUX_IOS_SIM_FFMPEG_TIMEOUT_S); without slim (or
#               with CMUX_IOS_SIM_SHIFTS=1), also ui-video-shifts.md and
#               ui-video.mp4.shifts.json: the jumps (layout shifts), blinks and
#               staggered settles in the video (recording-shifts-report.py,
#               report only, bounded by CMUX_IOS_SIM_SHIFTS_TIMEOUT_S). Once
#               ui-video-small.mp4 succeeds (and any shift report has finished),
#               the redundant 1+ GB raw ui-video.mp4 is dropped before zipping
#               evidence.zip unless CMUX_IOS_SIM_KEEP_RAW_VIDEO=1; if transcode
#               fails or is skipped, ui-video.mp4 stays as fallback (except in
#               slim mode, which always omits it).
#             slim    skip the simulator .app.zip archive and layout-shift video
#               analysis, leave *.app.zip, any .mov and the full ui-video.mp4 out
#               of evidence.zip (including on failure exits), and list what was
#               left out (with sizes) in slim.txt: ios_verify.py reads only the
#               screenshots and the small video, and a whole 500+ MB zip over a
#               lane VM's proxy route took past 19 minutes (2026-11-29). Rerun
#               without slim (and CMUX_IOS_SIM_KEEP_RAW_VIDEO=1 for the full
#               video) for the app, layout-shift report, or raw recording.
#             profile record a CPU stack-sampling profile of the UI test run:
#               `xctrace record --instrument 'Time Profiler' --attach PID` on
#               the app the tests launch (a simulator app is a host process),
#               attached when it appears, so the profile starts a few seconds
#               after launch and holds the first launch only; needs ui=. Not
#               --all-processes: 100 s of every host process wrote 1.4 GB of
#               samples that xctrace could not save within 800 s (job
#               b9de5b4d, 2026-12-15). Not the 'Time Profiler'
#               template: its os_log data source scans the host's whole log
#               store when the recording stops and never finishes on the
#               fleet's long-running hosts, and `--device <simulator>` never
#               starts (Xcode 26.6, 2026-11-14). The artifact gets
#               ui-profile.trace.zip (open it in Instruments; dropped above
#               2 GiB), ui-profile-toc.xml, ui-profile.log and
#               ui-profile-summary.md/.json (scripts/ci/ios_sim_time_profile.py):
#               per process, CPU and main-thread ms, and the symbols with the
#               most main-thread time, self and total. A profile that has no
#               time-profile samples fails the step. Profiled runs are slower;
#               do not read timings from them next to unprofiled ones.
#           The artifact keeps each run's log, its console output (a test's
#           print lines, e.g. benchmark numbers) and its per-test results.
#   bench   build, plus the in-app flood benchmark (TerminalFloodBench,
#           verify/terminal-flood.md) on PTY recordings made on the worker:
#             cat     `cat` of a 6 MB source file
#             vim     vim scrolling that file a line per redraw (Ctrl-E)
#             top     top refreshing once a second (htop when installed)
#           Each recording is replayed at the rate the program wrote it (capped
#           at 50 Mbit/s), with screenshots during and after the flood.
#   screen-proof
#           Protected manual ios-screen-sharing-proof.yml only: a completed
#           tagged Mac bundle, mounted phone start/input/Stop, sanitized receipt.
#   all     build, test and bench.
#   shots   build, plus one screenshot per scene, in dark and in light, from
#           the app's own DEBUG launch arguments and demo drivers (mock data,
#           setup marked complete). Each later argument is one scene,
#           `name=WORD,WORD,...`: the words are launch arguments (commas stand
#           for spaces, which fleet step arguments cannot hold), and leading
#           KEY=VALUE words are the app's environment, e.g.
#             --arg shots --arg devices=-cmux-mobile-settings-page,devices \
#               --arg feed=CMUX_MOBILE_FEED_STRESS=60,-cmux-mobile-tab,feed
#           Run it at the base and at the head for a PR's before and after.
#           A scene's leading SHOT_WAIT=N word (seconds, 1-60) is not passed to
#           the app: it is that scene's wait before the shot (default 5).
#           The scene `appstore=iphone-6.9` (not a screen) makes the run App Store
#           screenshots: the 6.9" iPhone (iPhone 17 Pro Max, else 16 Pro Max;
#           no other phone), the status bar overridden to 9:41 with full
#           signal and battery (`simctl status_bar override`), and each shot
#           checked to be the 6.9" display's portrait size (1320x2868 or
#           1290x2796) and written without an alpha channel (png_opaque.py),
#           or the step fails, e.g.
#             --arg shots --arg appstore=iphone-6.9 --arg 01-home=-cmux-mobile-tab,home
#           The scene `statusbar=clean` (not a screen) overrides the status bar the same way on any
#           iPhone, with no size or alpha checks: the screen-parity goldens
#           (cmux-next-ios/verify/screen-parity/shots.sh fleet).
#   clips   build, plus the What's New clip of one iPhone highlight
#           (release-notes/next/clips/ID.json with "app": "iphone"): the app
#           runs the spec's scene (DEBUG launch arguments, demo drivers, mock
#           data) while `simctl io recordVideo` records the screen, and
#           whats-new-clips.py record-iphone writes whats-new-clips/ROLE/ID/
#           (manifest.json, capture.mp4) for publish-auto. Arguments (each `--arg`):
#             id=ID              the highlight (required)
#             roles=after,before what to record (default after); before is
#                                the app at base= on the same simulator
#             base=SHA           the commit before the highlight (with before)
#           The artifact whats-new-clips.zip holds only the clips folder; the
#           media workflow's iphone-clips job fetches it.
#   ux-parity ui=SUITE base=SHA   (through the fleet controller: shots ux-parity=SUITE base=SHA)
#           The UX parity gate (rule 8 of cmux-next-ios/docs/infinite-lists.md; how to add a list:
#           cmux-next-ios/verify/ux-parity/README.md): `test ui=SUITE config=demo slim` with Reduce
#           Motion on and the status bar at 9:41, then the same UI test products run again against
#           the app built at SHA (the shipped look; like listperf's base=, nothing grafted: the
#           .xctestrun's target app is pointed at the base app), on the same simulator, the app
#           uninstalled before each run. scripts/ci/ios_ux_parity.py pairs the two runs' stills
#           (uistate~~GROUP~~STATE~~LOOK) and writes ux-parity/ (REPORT.md: the pass/fail table,
#           verdict.json, STATE-LOOK-before/after/diff.png). The step fails when a state differs in
#           more than 1% of its pixels (channel tolerance 16, status bar masked) or either side
#           missed it. The base's attachments are in ui-base-attachments/.
#   theme-relaunch [N]   (through the fleet controller: shots theme-relaunch=N, the same step)
#           build, plus the cached Mac theme across relaunch (R&D card rc-3586df8c): mock data,
#           setup marked complete, no Mac. One launch with no theme ever applied (the stock
#           reference), one with `-cmux-mobile-mac-appearance mocha-wallpaper` (a dark Mac theme
#           and a wallpaper, applied and kept as hostd's frame would be: the themed reference),
#           then N (1-20, default 10) terminate-and-relaunch cycles with no fixture and no Mac,
#           each a burst of screenshots from launch and a settled one, and the cache file's
#           digest before each. ios_theme_relaunch_count.py counts the relaunches with a frame
#           nearer the stock screen than the themed one; SUMMARY.md has "theme lost on K of N".
#           The artifact keeps theme-relaunch/ (every frame, verdict.json).
#   chief-live-perf / chief-live-perf-baseline
#           Three Chief layout measurements on one simulator, reusing test
#           DerivedData. Copy the identical head benchmark test to the baseline
#           tree; baseline mode selects its original-view adapter.
#           bench/ retains each log, console output and result bundle.
#   pair-e2e
#           build, plus a tagged DEBUG cmux NEXT Mac app built here
#           (reload.sh), and pairing by its QR code end to end
#           (cmux_next_pair_e2e.py): the Mac's Mobile Pairing link, opened on
#           the iPhone, pairs it with no Allow prompt and no test seed. Screens
#           of the Mac page (never while it shows a code: its image carries
#           the token), the phone's Settings > Devices (a base ref gives
#           the "before") and its scanner with the camera off; the Mac's
#           pairing log, hostd's log and paired-devices.json, keys redacted.
#           Then the upload leg: the phone streams a sparse ~150 MB file (past
#           the old 100 MiB cap) to the Mac with its own LinkUpload, and the
#           stored file's size and SHA-256 must match (UploadProbe.swift).
#           Optional upload words (each one `--arg`): upload-mb=N (N MiB, 1-4096,
#           instead of ~150 MB), upload-random (random bytes, as a video's, not a
#           sparse file), upload-relay (the phone's link relay only),
#           upload-block-udp (the phone's link with UDP blocked), upload-wait=S
#           (seconds to wait for the probe's result, 60-3600, default 300),
#           reconnect-drops=10,60 (FlowSuite's reconnect-after-drop: the Mac app and
#           its hostd freeze for each drop; the phone must reattach within 30 s
#           with no tap; reconnect-after-drop.mp4 records the phone).
#           flaps=N (1-99: a flapping Wi-Fi/cellular path, ask-7a463b923d; N flips
#           alternate UDP blocked and all blocked through the pf anchor
#           com.apple/cmuxflap, `sudo -n pfctl`; one row per flip, time from
#           unblock to the phone attached again, p50/p95/max, flaps.json; no
#           root pf is NOT RUN, a failure).
#           webpane (in place of the theme, upload, attach and restart legs): the
#           Mac's React agent pane on the paired phone (AgentPaneWebView, DEBUG
#           -cmux-mobile-web-pane) against the rig Mac's acpmux; passes when the
#           page loads, acpmux answers its connection and the pane draws its
#           composer (screens/web-pane.png, the times in SUMMARY.md).
#           terminal (in place of the theme, upload, attach and restart legs): the
#           phone driving the paired Mac's real terminal (DEBUG live-terminal demo,
#           composer typed by AXe, key bar ^C): echo round trip, a 5000-line burst,
#           less on the alternate screen, Ctrl-C, output printed while the phone is
#           gone shown after its relaunch, input after it; each step checked on the
#           phone's screen rows and on the Mac (the iOS E2E workflow's mac-ios-e2e).
#   open-live [runs=N]   (also `pair-e2e open-live=N`, `shots open-live=N`)
#           pair-e2e, then one Claude chat on the paired Mac and N (5-20, default 5)
#           launches of the phone into it (CMUX_MOBILE_OPEN_URL=cmux://tab/ID): launch
#           to the chat's latest output line on screen, in ms (LaunchMarks
#           chat_latest_output_frame), idle fixture and duress (the chat streams a
#           long reply as the phone opens); open-live.mp4 and open-live.json. Send it
#           with `cmux-ci run --sign-in agent`.
#   listperf
#           build, plus the list frame-rate rig (ListStressRig,
#           verify/listperf/): each case launches the Demo app with
#           CMUX_MOBILE_LIST_SCREEN and its settings, waits for it to exit after
#           its scroll passes, and keeps its framelog.jsonl and summary
#           (verify/feedperf/summarize.py: the POOLED autoscroll line and each
#           -open window). Optional arguments (each one `--arg`):
#             base=SHA     also build SHA (a commit with the rig's files, e.g. the
#                          PR's base with them grafted on) in a worktree of this
#                          checkout, and run every case on both apps, base then
#                          head, on the one simulator: a same-harness before/after
#             reps=N       repetitions of every case (1-5, default 2)
#             cases=A,B    cases by label (default ws-200-live4, chat-40-stream,
#                          chat-40, diff-2400, tabs-30-stream); the labels (a
#                          branch's verify/listperf/final.sh runs the same):
#                          ws-200 ws-200-live4 ws-500-live8 home-300
#                          home-25-live (300 rows, 25 live Chiefs: 60 typing or
#                          new-message changes a second through MacHomeFeed's event
#                          path) home-5000 (5000 rows, idle; one pass at 4000 pt/s,
#                          so both windows fit the 300 s launch bound)
#                          chat-40 chat-200 chat-40-stream tabs-30 tabs-30-stream
#                          tabs-80 diff-2400 diff-2400-pan artifacts-40 feed-ref
#                          subagent-200 (a finished subagent, 200 transcript items)
#                          subagent-stream (a running subagent, 40 items, a token
#                          every 20 ms, 5 siblings changing state)
#                          subagent-2000 (2000 items; one pass, for the 300 s bound)
#                          subagents-list-60 (60 subagents 3 deep, 10 changing 4 Hz)
#                          events-500 (Event Inspector, 500 records, some ~160 KB)
#                          events-burst (events-500, then 2000 records in 1 s)
#                          events-filter (events-500 at 20 records/s while "tool_call"
#                          is typed into Filter and cleared, repeating)
#                          ws-10000 (10,000 workspaces, one pass at 8000 pt/s: MEM-CAP)
#                          ws-heavy-live feed-live ws-2000 (the first two: a
#                          busy Mac on the real live path, ListStressSettings
#                          CMUX_MOBILE_LIST_FLOOD)
#                          ws-heavy-live-ls ws-500-live8-ls (those cases with the
#                          Workspaces list's live structure on, DEV
#                          workspaces.liveStructure: no reorder held while
#                          scrolling, every structure change animated)
#                          coord-sim (a heavy coordinator chat from coord-sim
#                          streaming at 10x while it scrolls; its attach ms and
#                          memory lines are in listperf/<run>.jsonl)
#                          A row's rig knobs may exist only on a feature branch's
#                          app; the table is data.
#           SUMMARY.md gets one row per window; the artifact keeps listperf/.
#   energy
#           build, plus the battery and memory bench (cmux-next-ios/verify/energy.md):
#           each case launches the Demo app in mock mode on a list rig screen
#           (CMUX_MOBILE_LIST_*), waits for the rig's ready line in its log,
#           then reads the app process's kernel counters once a second
#           (proc_pid_rusage, energy_rusage.py: CPU %, wakeups/s, energy in
#           mW, memory footprint). The first rep of a busy case (stream,
#           scroll) then records 15 s of `xctrace --instrument 'Time Profiler'`
#           on each side: the main-thread top symbols go to the step log and
#           energy/profile-RUN/ (summary.md, summary.json, time.trace.zip).
#           Optional arguments (each one `--arg`):
#             base=SHA     also build SHA and run every case on both apps, base
#                          then head, on the one simulator (as listperf's base=)
#             reps=N       repetitions of every case (1-5, default 1)
#             seconds=S    seconds sampled per case (10-1800, default 30)
#             cases=A,B    cases by label (default: every case but drift-30m,
#                          hidden-terminals-4, the running-chat ones and the
#                          ws-10000 ones):
#                          idle-home idle-home-5000 idle-chat-400 tabs-10
#                          idle-ws-10000 scroll-ws-10000 (10,000 workspaces held, then
#                          scrolled top to bottom and back at 8000 pt/s, always
#                          sampled 120 s: the Workspaces list's MEM-CAP)
#                          scroll-chat-200 stream-chat background-home drift-30m
#                          hidden-terminals-4 (4 warm terminal tabs streaming,
#                          hidden behind the workspaces list)
#                          idle-chat-40 working-chat working-chat-away working-chat-bg
#                          (a chat with one running turn, its elapsed time live: on screen,
#                          scrolled away, the app in the background; each counts the
#                          time's redraws, `label ticks` in SUMMARY.md)
#                          typical-hour-pty typical-hour-lean (10 minutes of a
#                          visible Claude Code terminal replaying its recorded
#                          session, as PTY bytes or as lean frames, the app's own
#                          DaemonTerminalSession on a fake Mac; x6 for an hour)
#           SUMMARY.md gets one row per run; the artifact keeps energy/.
#   handoff tag=TAG   (through the fleet controller: shots handoff=TAG, the same step)
#           the end-of-task build of the cmux-next iPhone app for one task tag
#           (cmux-next-ios/scripts/review.sh runs it): the Demo configuration
#           (optimized, DEBUG developer surface, so automated dev sign-in
#           works) with bundle dev.cmux.mobile.TAG, display name "cmux TAG"
#           and this commit in Info.plist, for the simulator and for devices.
#           The device app is unsigned (CODE_SIGNING_ALLOWED=NO); the person's
#           Mac signs it with its Apple Development identity. Then the
#           simulator check: the app signed in with the agent account's session
#           from the submitter's Mac (cmux-ci run --sign-in agent, read with
#           scripts/lib/fleet-signin-session.sh, never printed), proven by
#           its DEBUG readiness receipt (session auto_login), then relaunched
#           with no credentials and proven again (session restored), with a
#           screenshot of each and a recording. The artifact (evidence.zip)
#           holds both apps zipped, handoff.json (the build's identity and the
#           simulator verdict), the screens and the recording. A simulator
#           check that fails keeps the step green with the verdict in
#           handoff.json, so the device app still comes back.
#
# Isolation: the step makes its own simulator device set under its checkout
# (`simctl --set`), so it never lists, boots or deletes another simulator, and
# deletes the set when it ends. Every simulator comes from sim_create, which a
# fleet worker may serve slim (see sim_create below). The artifact holds the screenshots, each
# benchmark's flood-bench.json, the app log, the test summary, SUMMARY.md, the
# built app (zipped) and the PTY recordings with their replay rates.
set -euo pipefail
trap 'echo "cmux-next-ios-sim.sh: line $LINENO exited $? ($BASH_COMMAND)" >&2' ERR

# shellcheck source-path=SCRIPTDIR source=../cmux-next/lib/fleet-only.sh
source "$(dirname "${BASH_SOURCE[0]}")/../cmux-next/lib/fleet-only.sh"
cmux_next_require_fleet cmux-next-ios-sim.sh "xcodebuild and an iOS simulator" "cmux-next-ios kit tests" \
  "cmux-ci run --class simulator --script scripts/ci/cmux-next-ios-sim.sh --ref SHA --arg bench --artifact artifacts/ios-sim/evidence.zip"

mode="${1:-build}"
# The simulator's options, taken out of the arguments before each mode reads its own, so they go
# after any MODE that boots a simulator, in any order (each at most once):
#   device=NAME      that iPhone device type instead of the default (the first of ios_sim_runtime.py's
#                    PHONES): its name ("iPhone 16e"), the same with commas for spaces
#                    (device=iPhone,16e: fleet step arguments hold no spaces) or its identifier's last
#                    part (device=iPhone-SE-3rd-generation, for a name with parentheses). Every
#                    simulator of the step (the app's, the kit and UI tests', the Chief benchmark's)
#                    is that type. A type the runtime lacks fails the step with exit 3 and the
#                    runtime's iPhone types, before anything is built; never another device.
#                    device=ipad-13 (or a 13-inch iPad's name) is the 13-inch iPad App Review judges
#                    the app on, device=ipad-air-11 the iPad Air 11-inch (M3) of the 2026-12-03
#                    rejection (ios_sim_runtime.py IPAD_REVIEW, ios-review-gate.yml's iPad leg). The
#                    app uses the device family declared by project.yml, so native iPad runs exercise
#                    the same wide layout the shipping app provides. iPad mini remains the foldable
#                    stand-in when the Duo leg runs.
#   reducemotion=1   Reduce Motion on in every simulator of the step, before the app first launches
#                    (`defaults write com.apple.Accessibility ReduceMotionEnabled` inside the booted
#                    simulator), read back there and written to SUMMARY.md; the DEBUG app logs
#                    UIAccessibility.isReduceMotionEnabled at launch and SUMMARY.md quotes that line.
# SUMMARY.md names the device type the step ran on. shots therefore has no scene named device or
# reducemotion.
sim_device=""
reduce_motion=0
if [[ $# -gt 1 ]]; then
  sim_rest=()
  for arg in "${@:2}"; do
    case "$arg" in
      device=*)
        [[ -z "$sim_device" ]] || { echo "cmux-next-ios-sim.sh: device= given twice" >&2; exit 2; }
        sim_device="${arg#device=}"
        device_pattern='^[A-Za-z0-9][A-Za-z0-9 ,._()-]*$'
        [[ "$sim_device" =~ $device_pattern ]] ||
          { echo "cmux-next-ios-sim.sh: device= wants an iPhone device type name, e.g. device=iPhone,16e (or device=ipad-13), got '$sim_device'" >&2; exit 2; } ;;
      reducemotion=1) reduce_motion=1 ;;
      reducemotion=*) echo "cmux-next-ios-sim.sh: reducemotion takes only reducemotion=1, got '$arg'" >&2; exit 2 ;;
      *) sim_rest+=("$arg") ;;
    esac
  done
  set -- "$1" ${sim_rest[@]+"${sim_rest[@]}"}
fi
if [[ ( "$mode" == release-build || "$mode" == ui-build ) && ( -n "$sim_device" || $reduce_motion -eq 1 ) ]]; then
  echo "cmux-next-ios-sim.sh: $mode boots no simulator; it takes no device= or reducemotion=" >&2; exit 2
fi
# ux-parity (MODE above), also through the shots form until the controller lists it:
# `shots ux-parity=SUITE base=SHA` is `ux-parity ui=SUITE base=SHA`. It becomes a `test ui=SUITE config=demo
# slim` (Demo: the base app's configuration, build_base_app) with parity_base set, Reduce Motion on (no shimmer
# or transition mid-flight in a still) and the status bar overridden.
parity_base=""
if [[ ( "$mode" == shots || "$mode" == ux-parity ) && $# -eq 3 ]]; then
  parity_suite="" parity_sha=""
  for word in "${@:2}"; do
    case "$mode:$word" in
      shots:ux-parity=*) parity_suite="${word#ux-parity=}" ;;
      ux-parity:ui=*) parity_suite="${word#ui=}" ;;
      *:base=*) parity_sha="${word#base=}" ;;
    esac
  done
  if [[ "$mode" == ux-parity || -n "$parity_suite" ]]; then
    [[ "$parity_suite" =~ ^[A-Za-z0-9_]+$ && "$parity_suite" != *ColdUITests && "$parity_suite" != *ColdLiveUITests ]] ||
      { echo "cmux-next-ios-sim.sh: ux-parity wants ui=SUITE (one warm CmuxMobileAppUITests suite, not a cold one), got '$parity_suite'" >&2; exit 2; }
    [[ "$parity_sha" =~ ^[0-9a-f]{40}$ ]] ||
      { echo "cmux-next-ios-sim.sh: ux-parity wants base=SHA (40 hex: the shipped look), got '$parity_sha'" >&2; exit 2; }
    # Parity stills are compared only on a standard iPhone (Aziz, 2026-12-03: never an iPad, never a
    # foldable or dual-screen variant): iPhone 17 Pro unless device= names another standard iPhone.
    case "${sim_device:-iPhone,17,Pro}" in
      "iPhone,17,Pro"|"iPhone 17 Pro"|"iPhone-17-Pro"|"iPhone,17,Pro,Max"|"iPhone 17 Pro Max"|"iPhone-17-Pro-Max"|\
      "iPhone,16e"|"iPhone 16e"|"iPhone-16e"|"iPhone-SE-3rd-generation") sim_device="${sim_device:-iPhone,17,Pro}" ;;
      *) echo "cmux-next-ios-sim.sh: ux-parity runs only on a standard iPhone (iPhone 17 Pro, 17 Pro Max, 16e, SE), got device=$sim_device" >&2; exit 2 ;;
    esac
    parity_base="$parity_sha"
    reduce_motion=1
    set -- test "ui=$parity_suite" config=demo slim
    mode=test
  fi
elif [[ "$mode" == ux-parity ]]; then
  echo "cmux-next-ios-sim.sh: ux-parity takes ui=SUITE and base=SHA" >&2; exit 2
fi
# handoff through the fleet controller's shots form: the controller's MODE list (hq
# build-fleet/cmd/controller/ios_next_sim_step.go iosNextSimModes) does not name handoff yet, and
# shots takes name=WORDS scenes, so `shots handoff=TAG` (exactly that one scene) is handoff tag=TAG.
# `shots handoff=TAG nightly=BUILD` is handoff tag=TAG nightly=BUILD (the NIGHTLY attach, below).
if [[ "$mode" == shots && ( $# -eq 2 || ( $# -eq 3 && "${3:-}" == nightly=* ) ) && "${2:-}" == handoff=* ]]; then
  set -- handoff "tag=${2#handoff=}" ${3:+"$3"}
  mode=handoff
fi
# theme-relaunch through the shots form too (shots theme-relaunch=N), until the controller lists it.
if [[ "$mode" == shots && $# -eq 2 && "${2:-}" == theme-relaunch=* ]]; then
  set -- theme-relaunch "${2#theme-relaunch=}"
  mode=theme-relaunch
fi
# try (also sent as `shots try=dev`) built the shared, untagged cmux Dev app for cmux-next-ios/scripts/try.sh.
# Both are gone (2026-12-08): an iPhone dev build to hand over is the tagged hand-off, review.sh.
if [[ "$mode" == try || ( "$mode" == shots && "${2:-}" == try=dev ) ]]; then
  echo "cmux-next-ios-sim.sh: try mode is removed. For an iPhone dev build to hand over, run cmux-next-ios/scripts/review.sh --tag <task-slug> from the worktree" >&2
  exit 2
fi
# open-live: pair-e2e (the tagged Mac app, QR pairing with no seed), then one Claude chat on that Mac
# and RUNS launches of the phone straight into it, each timed from process start to the chat's latest
# output line on screen (LaunchMarks chat_latest_output_frame), at rest (idle fixture) and while the
# chat streams a long reply (duress), with the screen recorded (open-live.mp4, open-live.json).
# Forms: `open-live [runs=N]`, and `pair-e2e open-live=N` / `shots open-live=N` while the fleet
# controller's MODE list does not name open-live. N is 5-20 (default 5). Send it with
# `cmux-ci run --sign-in agent`: both apps sign in from the step's agent session.
if [[ "$mode" == open-live || ( ( "$mode" == pair-e2e || "$mode" == shots ) && $# -eq 2 && "${2:-}" == open-live=* ) ]]; then
  open_live_runs=5
  [[ "${2:-}" == open-live=* ]] && open_live_runs="${2#open-live=}"
  [[ "$mode" == open-live && "${2:-}" == runs=* ]] && open_live_runs="${2#runs=}"
  [[ "$open_live_runs" =~ ^[0-9]+$ && $open_live_runs -ge 5 && $open_live_runs -le 20 ]] ||
    { echo "cmux-next-ios-sim.sh: open-live wants runs=N (or open-live=N), N from 5 to 20, got '$open_live_runs'" >&2; exit 2; }
  export CMUX_PAIR_E2E_OPEN_LIVE_RUNS="$open_live_runs"
  set -- pair-e2e
  mode=pair-e2e
fi
case "$mode" in build|release-build|test|bench|all|pair-e2e|screen-proof|shots|clips|chief-live-perf|chief-live-perf-baseline|listperf|energy|handoff|theme-relaunch|ui-build) ;; *) echo "cmux-next-ios-sim.sh: MODE is build, release-build, ui-build, test, bench, all, pair-e2e, screen-proof, shots, clips, chief-live-perf, chief-live-perf-baseline, listperf, energy, handoff or theme-relaunch, got '$mode'" >&2; exit 2 ;; esac
release_sign=""
if [[ "$mode" == release-build && $# -eq 2 && "$2" == sign=adhoc ]]; then
  release_sign=adhoc
  set -- "$1"
fi
if [[ "$mode" == release-build && $# -ne 1 ]]; then
  echo "cmux-next-ios-sim.sh: $mode takes no further arguments but sign=adhoc" >&2; exit 2
fi
if [[ "$mode" == screen-proof ]]; then
  [[ $# -eq 1 && "${GITHUB_ACTIONS:-}" == true ]] || {
    echo "screen-proof requires its protected Actions workflow" >&2; exit 2;
  }
  for key in CMUX_SCREEN_PROOF_SOURCE CMUX_SCREEN_PROOF_MAC_JOB CMUX_SCREEN_PROOF_ARTIFACT; do
    [[ -n "${!key:-}" ]] || { echo "screen-proof missing artifact binding" >&2; exit 2; }
  done
  [[ "$(git rev-parse HEAD)" == "$CMUX_SCREEN_PROOF_SOURCE" ]] || exit 2
  python3 -I scripts/ci/cmux_next_screen_sharing_proof.py --preflight
fi
scenes=()
appstore=0
clean_status_bar=0
for scene in "${@:2}"; do
  if [[ "$mode" == shots && "$scene" == appstore=iphone-6.9 ]]; then appstore=1; clean_status_bar=1
  elif [[ "$mode" == shots && "$scene" == statusbar=clean ]]; then clean_status_bar=1
  else scenes+=("$scene"); fi
done
theme_relaunches=10
if [[ "$mode" == theme-relaunch ]]; then
  [[ $# -le 2 ]] || { echo "cmux-next-ios-sim.sh: theme-relaunch takes at most one argument, the relaunch count" >&2; exit 2; }
  if [[ $# -eq 2 ]]; then theme_relaunches="$2"; fi
  [[ "$theme_relaunches" =~ ^([1-9]|1[0-9]|20)$ ]] ||
    { echo "cmux-next-ios-sim.sh: theme-relaunch wants a count of 1-20, got '$theme_relaunches'" >&2; exit 2; }
fi
# handoff's one argument: the task tag (already a slug: lowercase letters, digits, dashes).
# With nightly=BUILD (latest or a NIGHTLY build number) it is the NIGHTLY attach instead: the untagged cmux
# Dev app (dev.cmux.mobile.dev, the default build space a published NIGHTLY Mac is in) on the
# simulator, signed in from the step's session, attached to a side copy of that NIGHTLY's terminal on this
# Mac, both screens recorded (scripts/ci/cmux_next_nightly_attach.py). Leo, 2026-11-28 (ask-ef11d55db3):
# "can't connect to [his Mac] (NIGHTLY) on my connected iphone". Send it with
#   cmux-ci run --class simulator --label gui-session-v1 --sign-in agent --script scripts/ci/cmux-next-ios-sim.sh \
#     --arg=shots --arg=handoff=TAG --arg=nightly=latest
handoff_tag="" handoff_nightly=""
if [[ "$mode" == handoff ]]; then
  [[ ( $# -eq 2 || ( $# -eq 3 && "${3:-}" =~ ^nightly=(latest|[0-9]{1,16})$ ) ) && "${2:-}" == tag=* ]] ||
    { echo "cmux-next-ios-sim.sh: handoff takes tag=TAG and optionally nightly=latest|BUILD" >&2; exit 2; }
  handoff_tag="${2#tag=}"
  [[ $# -eq 3 ]] && handoff_nightly="${3#nightly=}"
  # The one tag rule of every build entry point (reload.sh, review.sh): a canonical tag (its own slug, so
  # no two spellings share the space dev:<tag>), and none of the reserved ones: default, dev (the untagged cmux
  # Dev app of the NIGHTLY attach, which shows the person's real data), demo and prod (demo-build.sh's installs).
  # shellcheck source=scripts/lib/mobile-attach.sh
  source "$(dirname "${BASH_SOURCE[0]}")/../lib/mobile-attach.sh"
  cmux_attach_validate_dev_tag "$handoff_tag" || { echo "cmux-next-ios-sim.sh: handoff tag=$handoff_tag refused" >&2; exit 2; }
fi
if [[ "$mode" == shots && ${#scenes[@]} -eq 0 ]]; then
  echo "cmux-next-ios-sim.sh: shots needs one or more scenes after it, name=WORD,WORD,..." >&2; exit 2
fi

# pair-e2e's optional upload words (see MODE above), checked before anything is built.
pair_upload=()
if [[ "$mode" == pair-e2e && $# -gt 1 ]]; then
  for word in "${@:2}"; do
    case "$word" in
      upload-mb=*)
        n="${word#upload-mb=}"
        [[ "$n" =~ ^[1-9][0-9]{0,3}$ && "$n" -le 4096 ]] || { echo "cmux-next-ios-sim.sh: upload-mb= wants 1-4096, got '$n'" >&2; exit 2; }
        pair_upload+=(--upload-bytes "$((n << 20))") ;;
      upload-wait=*)
        n="${word#upload-wait=}"
        [[ "$n" =~ ^[1-9][0-9]{1,3}$ && "$n" -ge 60 && "$n" -le 3600 ]] || { echo "cmux-next-ios-sim.sh: upload-wait= wants 60-3600, got '$n'" >&2; exit 2; }
        pair_upload+=(--upload-wait "$n") ;;
      upload-random) pair_upload+=(--upload-random) ;;
      webpane|webpane=1) pair_upload+=(--web-pane) ;;
      terminal) pair_upload+=(--terminal) ;;
      upload-relay) pair_upload+=(--upload-relay-only) ;;
      upload-block-udp) pair_upload+=(--upload-block-udp) ;;
      reconnect-drops=*)
        n="${word#reconnect-drops=}"
        [[ "$n" =~ ^[1-9][0-9]{0,2}(,[1-9][0-9]{0,2}){0,3}$ ]] || { echo "cmux-next-ios-sim.sh: reconnect-drops= wants up to 4 comma-separated seconds (1-999), got '$n'" >&2; exit 2; }
        pair_upload+=(--reconnect-drops "$n") ;;
      flaps=*)
        n="${word#flaps=}"
        [[ "$n" =~ ^([1-9][0-9]?|duration:[1-9][0-9]{1,3},every:[1-9][0-9]?-[1-9][0-9]?)$ ]] || { echo "cmux-next-ios-sim.sh: flaps= wants 1-99 flips or duration:S,every:A-B (seconds), got '$n'" >&2; exit 2; }
        pair_upload+=(--flaps "$n") ;;
      *) echo "cmux-next-ios-sim.sh: pair-e2e takes upload-mb=N, upload-wait=S, upload-random, upload-relay, upload-block-udp, reconnect-drops=S,S, flaps=N|duration:S,every:A-B, webpane and terminal, got '$word'" >&2; exit 2 ;;
    esac
  done
fi

# test's optional selection (see MODE above), checked before anything is built.
kit_only=()
kit_env=()
ui_suites=()
ui_cold=()
ui_video=0
ui_profile=0
ui_slim=0
ui_config=""
duress_specs=()
net_profiles=()
ui_products_job=""
if [[ "$mode" == ui-build ]]; then
  case "$#:${2:-}" in
    2:config=debug) ui_config=Debug ;;
    2:config=demo) ui_config=Demo ;;
    *) echo "cmux-next-ios-sim.sh: ui-build takes exactly config=debug or config=demo" >&2; exit 2 ;;
  esac
fi
if [[ "$mode" == test && $# -gt 1 ]]; then
  for sel in "${@:2}"; do
    case "$sel" in
      only=?*)
        IFS=',' read -r -a items < <(printf '%s\n' "${sel#only=}")
        for item in "${items[@]}"; do
          [[ "$item" =~ ^[A-Za-z0-9_]+(/[A-Za-z0-9_]+){0,2}$ ]] ||
            { echo "cmux-next-ios-sim.sh: only= wants TARGET/SUITE names, got '$item'" >&2; exit 2; }
          # The first part is a CmuxMobileKit test target: a wrong one ran every other test and matched none,
          # found only after a full build (dd16fd89, 2026-11-27). Refuse it here, before anything is built.
          [[ ! -d cmux-next-ios/CmuxMobileKit/Tests || -d "cmux-next-ios/CmuxMobileKit/Tests/${item%%/*}" ]] ||
            { echo "cmux-next-ios-sim.sh: only= '$item': '${item%%/*}' is not a CmuxMobileKit test target (one of: $(ls cmux-next-ios/CmuxMobileKit/Tests | tr '\n' ' '); UI suites go in ui=)" >&2; exit 2; }
          kit_only+=("-only-testing:$item")
          [[ "$item" == */TickHarnessCellsTests* ]] && kit_env+=(TEST_RUNNER_CMUX_TICK_HARNESS=1)
          [[ "$item" == */Resume*BenchTests* ]] && kit_env+=(TEST_RUNNER_CMUX_RESUME_LIVE_BENCH=1)
        done ;;
      wire=?*)
        # wire=RTT_MS:BYTES_PER_SECOND: the chat-speed live tests time their reads at this link (a phone's
        # measured one) in place of their own (ChatLongTurnMiddleLiveTests.askedWire).
        [[ "${sel#wire=}" =~ ^([0-9]+):([0-9]+)$ ]] ||
          { echo "cmux-next-ios-sim.sh: wire= wants RTT_MS:BYTES_PER_SECOND, got '${sel#wire=}'" >&2; exit 2; }
        kit_env+=("TEST_RUNNER_CMUX_MOBILE_WIRE_RTT_MS=${BASH_REMATCH[1]}" "TEST_RUNNER_CMUX_MOBILE_WIRE_BPS=${BASH_REMATCH[2]}") ;;
      ui=?*)
        IFS=',' read -r -a items < <(printf '%s\n' "${sel#ui=}")
        for item in "${items[@]}"; do
          item="${item#CmuxMobileAppUITests/}"
          [[ "$item" =~ ^[A-Za-z0-9_]+(/[A-Za-z0-9_]+)?$ ]] ||
            { echo "cmux-next-ios-sim.sh: ui= wants CmuxMobileAppUITests suite names, got '$item'" >&2; exit 2; }
          # ui= names SUITE or SUITE/test in the one UI target; a leading CmuxMobileAppUITests/ is dropped. Any other
          # first part must be a suite class in cmux-next-ios/UITests: a target name there (CmuxMobileUITests/X) was
          # read as a suite, ran the whole target and matched no test, after a full build (dd16fd89, 2026-11-27).
          [[ ! -d cmux-next-ios/UITests ]] || grep -rqE "^(final )?class ${item%%/*}\b" cmux-next-ios/UITests ||
            { echo "cmux-next-ios-sim.sh: ui= '$item': no UI test suite class ${item%%/*} in cmux-next-ios/UITests (ui= takes SUITE or SUITE/test of CmuxMobileAppUITests; kit tests go in only=)" >&2; exit 2; }
          # A suite named *ColdUITests or *ColdLiveUITests (SUITE or SUITE/test) runs each of its
          # test*Cold methods on a freshly booted simulator, CMUX_LAUNCH_COLD_RUNS times (default 10):
          # one cold launch per run.
          if [[ "${item%%/*}" == *ColdUITests || "${item%%/*}" == *ColdLiveUITests ]]; then ui_cold+=("$item"); else ui_suites+=("-only-testing:CmuxMobileAppUITests/$item"); fi
        done ;;
      duress=?*)
        [[ "${sel#duress=}" =~ ^[a-z][a-z0-9_-]*(,[a-z_]+=[A-Za-z0-9._-]+)*$ ]] ||
          { echo "cmux-next-ios-sim.sh: duress= wants off or PRESET[,knob=value...], got '$sel'" >&2; exit 2; }
        duress_specs+=("${sel#duress=}") ;;
      coldruns=?*)
        [[ "${sel#coldruns=}" =~ ^[0-9]+$ ]] && (( ${sel#coldruns=} >= 1 && ${sel#coldruns=} <= 30 )) ||
          { echo "cmux-next-ios-sim.sh: coldruns= is 1-30, got '$sel'" >&2; exit 2; }
        export CMUX_LAUNCH_COLD_RUNS="${sel#coldruns=}" ;;
      net=?*)
        [[ "${sel#net=}" =~ ^(off|lte|lossy-3)$ ]] ||
          { echo "cmux-next-ios-sim.sh: net= wants off, lte or lossy-3, got '$sel'" >&2; exit 2; }
        net_profiles+=("${sel#net=}") ;;
      config=debug) ui_config=Debug ;;
      config=demo) ui_config=Demo ;;
      products=*)
        ui_products_job="${sel#products=}"
        [[ "$ui_products_job" =~ ^[0-9a-f]{24}$ ]] ||
          { echo "cmux-next-ios-sim.sh: products= wants a ui-build step's job id (24 hex), got '$ui_products_job'" >&2; exit 2; } ;;
      video) ui_video=1 ;;
      slim) ui_slim=1 ;;
      profile) ui_profile=1 ;;
      *) echo "cmux-next-ios-sim.sh: test takes only=LIST, ui=LIST, duress=SPEC, coldruns=N, net=PROFILE, config=debug|demo, products=JOB, video, slim and profile, got '$sel'" >&2; exit 2 ;;
    esac
  done
  if [[ -n "$ui_products_job" ]]; then
    # Products built elsewhere: warm UI suites in the build's config, nothing that builds here.
    [[ ${#ui_suites[@]} -gt 0 && ${#ui_cold[@]} -eq 0 && ${#kit_only[@]} -eq 0 && ${#duress_specs[@]} -eq 0 &&
      ${#net_profiles[@]} -eq 0 && $ui_profile -eq 0 && -n "$ui_config" ]] ||
      { echo "cmux-next-ios-sim.sh: products=JOB runs warm ui= suites with config= (the build's), without only=, cold suites, duress=, net= or profile" >&2; exit 2; }
    [[ -n "${CMUX_CI_UI_PRODUCTS:-}" && -f "${CMUX_CI_UI_PRODUCTS}" ]] ||
      { echo "cmux-next-ios-sim.sh: products=$ui_products_job needs the build's evidence.zip as the input ui-products (CMUX_CI_UI_PRODUCTS); this run has none" >&2; exit 2; }
  fi
  if [[ $ui_profile -eq 1 && $((${#ui_suites[@]} + ${#ui_cold[@]})) -eq 0 ]]; then
    echo "cmux-next-ios-sim.sh: profile records the UI test run; give it ui=SUITE,..." >&2; exit 2
  fi
  if [[ -z "$ui_config" ]]; then
    # Launch timing suites alone: an optimized (Demo) app, as every shipped build is (see config= above).
    ui_config=Debug
    if [[ $((${#ui_suites[@]} + ${#ui_cold[@]})) -gt 0 ]]; then
      ui_config=Demo
      # Guarded expansions: Bash 3.2 under set -u treats an empty array as unbound (only warm or only cold suites).
      for item in ${ui_suites[@]+"${ui_suites[@]#-only-testing:CmuxMobileAppUITests/}"} ${ui_cold[@]+"${ui_cold[@]}"}; do
        [[ "${item%%/*}" == LaunchTTI* ]] || { ui_config=Debug; break; }
      done
    fi
  fi
  if [[ ${#duress_specs[@]} -gt 0 && ( ${#ui_suites[@]} -eq 0 || $ui_profile -eq 1 || $ui_video -eq 1 ) && ${#ui_cold[@]} -eq 0 ]]; then
    echo "cmux-next-ios-sim.sh: duress= runs UI suites, without profile or video" >&2; exit 2
  fi
  if [[ ${#net_profiles[@]} -gt 0 && ${#ui_cold[@]} -eq 0 ]]; then
    echo "cmux-next-ios-sim.sh: net= is supported by a cold UI suite" >&2; exit 2
  fi
fi
run_kit=1

# listperf's cases (label, screen, settings), as verify/listperf/final.sh runs them.
listperf_table=(
  "ws-200          workspaces  LIST_COUNT=200"
  "ws-200-live4    workspaces  LIST_COUNT=200 LIST_LIVE_HZ=4"
  "ws-500-live8    workspaces  LIST_COUNT=500 LIST_LIVE_HZ=8"
  "home-300        home        LIST_COUNT=300"
  "home-25-live    home        LIST_COUNT=300 LIST_LIVE_HZ=20 LIST_LIVE_ROWS=3"
  "home-5000       home        LIST_COUNT=5000 LIST_PASSES=1 LIST_SPEED=4000"
  "chat-40         chat        LIST_COUNT=40"
  "chat-200        chat        LIST_COUNT=200"
  "chat-40-stream  chat        LIST_COUNT=40 LIST_STREAM=1"
  "tabs-30         tabs        LIST_COUNT=30"
  "tabs-30-stream  tabs        LIST_COUNT=30 LIST_STREAM=1"
  "tabs-80         tabs        LIST_COUNT=80"
  "diff-2400       diff        LIST_COUNT=3"
  "diff-2400-pan   diff        LIST_COUNT=3 LIST_PAN=1 LIST_PASSES=4 LIST_SPEED=800"
  "artifacts-40    artifacts   LIST_COUNT=40"
  "feed-ref        feed        FEED_STRESS=320"
  "subagent-200       subagent    LIST_COUNT=200"
  "subagent-stream    subagent    LIST_COUNT=40 LIST_STREAM=1"
  "subagent-2000      subagent    LIST_COUNT=2000 LIST_PASSES=1"
  "subagents-list-60  subagents   LIST_COUNT=60 LIST_LIVE_HZ=4"
  "events-500         inspector   LIST_COUNT=500"
  "events-burst       inspector   LIST_COUNT=500 LIST_STREAM=1"
  "events-filter      inspector   LIST_COUNT=500 LIST_LIVE_HZ=20 LIST_FILTER=tool_call"
  "ws-heavy-live   workspaces  LIST_FLOOD=45 LIST_FLOOD_ROWS=200 LIST_FLOOD_ADD_SECONDS=3 LIST_FLOOD_BURST=500 LIST_PASSES=3 LIST_SPEED=2400"
  "ws-heavy-live-ls  workspaces  LIST_FLOOD=45 LIST_FLOOD_ROWS=200 LIST_FLOOD_ADD_SECONDS=3 LIST_FLOOD_BURST=500 LIST_PASSES=3 LIST_SPEED=2400 LIST_LIVE_STRUCTURE=1"
  "ws-500-live8-ls   workspaces  LIST_COUNT=500 LIST_LIVE_HZ=8 LIST_LIVE_STRUCTURE=1"
  "feed-live       feed        LIST_FLOOD=45 LIST_FLOOD_ROWS=200 LIST_FLOOD_ADD_SECONDS=3 FEED_STRESS=320 LIST_PASSES=2 LIST_SPEED=2400"
  "ws-2000         workspaces  LIST_COUNT=2000 LIST_PASSES=1"
  "ws-10000        workspaces  LIST_COUNT=10000 LIST_PASSES=1 LIST_SPEED=8000"
  "coord-sim       chat        LIST_EVENTS=coord-sim LIST_PASSES=3"
)
listperf_base="" listperf_reps=2
listperf_cases=(ws-200-live4 chat-40-stream chat-40 diff-2400 tabs-30-stream)
if [[ "$mode" == listperf ]]; then
  for sel in "${@:2}"; do
    case "$sel" in
      base=*)
        listperf_base="${sel#base=}"
        [[ "$listperf_base" =~ ^[0-9a-f]{40}$ ]] || { echo "cmux-next-ios-sim.sh: base= wants a 40-character commit SHA, got '$listperf_base'" >&2; exit 2; } ;;
      reps=*)
        listperf_reps="${sel#reps=}"
        [[ "$listperf_reps" =~ ^[1-5]$ ]] || { echo "cmux-next-ios-sim.sh: reps= wants 1 to 5, got '$listperf_reps'" >&2; exit 2; } ;;
      cases=?*)
        IFS=',' read -r -a listperf_cases < <(printf '%s\n' "${sel#cases=}")
        for item in "${listperf_cases[@]}"; do
          printf '%s\n' "${listperf_table[@]}" | awk '{ print $1 }' | grep -qxF -- "$item" ||
            { echo "cmux-next-ios-sim.sh: no listperf case '$item'" >&2; exit 2; }
        done ;;
      *) echo "cmux-next-ios-sim.sh: listperf takes base=SHA, reps=N and cases=LIST, got '$sel'" >&2; exit 2 ;;
    esac
  done
fi
# energy's cases (label, screen, phase, seconds or "-", settings). The phase is what the app does
# while it is sampled: idle (holding the screen), scroll (the rig's passes), stream (a long answer
# streaming), background (another app in front). A seconds column overrides seconds=.
energy_table=(
  "idle-home        home    idle        -     LIST_COUNT=20 LIST_PASSES=0"
  "idle-home-5000   home    idle        -     LIST_COUNT=5000 LIST_PASSES=0"
  "idle-ws-10000    workspaces idle     -     LIST_COUNT=10000 LIST_PASSES=0"
  "scroll-ws-10000  workspaces scroll   120   LIST_COUNT=10000 LIST_PASSES=1 LIST_SPEED=8000"
  "idle-chat-400    chat    idle        -     LIST_COUNT=400 LIST_PASSES=0"
  "tabs-10          tabs    idle        -     LIST_COUNT=10 LIST_PASSES=0"
  "hidden-terminals-4 terminals stream -    LIST_COUNT=4 LIST_STREAM=1 LIST_PASSES=0"
  "idle-terminal     terminals idle   -     LIST_COUNT=1 LIST_PASSES=0 LIST_TERMINAL_VISIBLE=1"
  "visible-busy-terminal terminals stream - LIST_COUNT=1 LIST_STREAM=1 LIST_PASSES=0 LIST_TERMINAL_VISIBLE=1"
  "scroll-chat-200  chat    scroll      -     LIST_COUNT=200 LIST_PASSES=50 LIST_SETTLE=1"
  "stream-chat      chat    stream      -     LIST_COUNT=40 LIST_STREAM=1 LIST_PASSES=0"
  "background-home  home    background  -     LIST_COUNT=20 LIST_PASSES=0"
  "drift-30m        home    idle        1800  LIST_COUNT=20 LIST_PASSES=0"
  "idle-chat-40      chat    idle        -     LIST_COUNT=40 LIST_PASSES=0"
  "working-chat      chat    idle        -     LIST_COUNT=40 LIST_PASSES=0 LIST_SEND=1 LIST_HOLD_TURN=1 LIST_LEAVE_NEWEST=0"
  "working-chat-away chat    idle        -     LIST_COUNT=40 LIST_PASSES=0 LIST_SEND=1 LIST_HOLD_TURN=1"
  "working-chat-bg   chat    background  -     LIST_COUNT=40 LIST_PASSES=0 LIST_SEND=1 LIST_HOLD_TURN=1 LIST_LEAVE_NEWEST=0"
  "typical-hour-pty  hybrid  stream      600   HYBRID_BENCH_LOOP=1 HYBRID_BENCH_MODE=pty HYBRID_BENCH_FILE=@REPO@/cmux-next-ios/verify/agent-cli-hybrid/claude-code-2.1.310.json"
  "typical-hour-lean hybrid  stream      600   HYBRID_BENCH_LOOP=1 HYBRID_BENCH_MODE=lean HYBRID_BENCH_FILE=@REPO@/cmux-next-ios/verify/agent-cli-hybrid/claude-code-2.1.310.json"
)
energy_reps=1 energy_seconds=30
energy_cases=(idle-home idle-home-5000 idle-chat-400 tabs-10 scroll-chat-200 stream-chat background-home)
if [[ "$mode" == energy ]]; then
  for sel in "${@:2}"; do
    case "$sel" in
      base=*)
        listperf_base="${sel#base=}"
        [[ "$listperf_base" =~ ^[0-9a-f]{40}$ ]] || { echo "cmux-next-ios-sim.sh: base= wants a 40-character commit SHA, got '$listperf_base'" >&2; exit 2; } ;;
      reps=*)
        energy_reps="${sel#reps=}"
        [[ "$energy_reps" =~ ^[1-5]$ ]] || { echo "cmux-next-ios-sim.sh: reps= wants 1 to 5, got '$energy_reps'" >&2; exit 2; } ;;
      seconds=*)
        energy_seconds="${sel#seconds=}"
        [[ "$energy_seconds" =~ ^[0-9]+$ && "$energy_seconds" -ge 10 && "$energy_seconds" -le 1800 ]] ||
          { echo "cmux-next-ios-sim.sh: seconds= wants 10 to 1800, got '$energy_seconds'" >&2; exit 2; } ;;
      cases=?*)
        IFS=',' read -r -a energy_cases < <(printf '%s\n' "${sel#cases=}")
        for item in "${energy_cases[@]}"; do
          printf '%s\n' "${energy_table[@]}" | awk '{ print $1 }' | grep -qxF -- "$item" ||
            { echo "cmux-next-ios-sim.sh: no energy case '$item'" >&2; exit 2; }
        done ;;
      *) echo "cmux-next-ios-sim.sh: energy takes base=SHA, reps=N, seconds=S and cases=LIST, got '$sel'" >&2; exit 2 ;;
    esac
  done
fi
# clips' arguments (see MODE above). The before is built like listperf's base= (listperf_base).
clip_id="" clip_roles=(after)
if [[ "$mode" == clips ]]; then
  for sel in "${@:2}"; do
    case "$sel" in
      id=*)
        clip_id="${sel#id=}"
        [[ "$clip_id" =~ ^[a-z0-9][a-z0-9-]{0,79}$ ]] || { echo "cmux-next-ios-sim.sh: id= wants a highlight id, got '$clip_id'" >&2; exit 2; } ;;
      roles=after|roles=before|roles=after,before)
        IFS=',' read -r -a clip_roles < <(printf '%s\n' "${sel#roles=}") ;;
      base=*)
        listperf_base="${sel#base=}"
        [[ "$listperf_base" =~ ^[0-9a-f]{40}$ ]] || { echo "cmux-next-ios-sim.sh: base= wants a 40-character commit SHA, got '$listperf_base'" >&2; exit 2; } ;;
      *) echo "cmux-next-ios-sim.sh: clips takes id=ID, roles=after|before|after,before and base=SHA, got '$sel'" >&2; exit 2 ;;
    esac
  done
  [[ -n "$clip_id" ]] || { echo "cmux-next-ios-sim.sh: clips needs id=ID" >&2; exit 2; }
  if [[ " ${clip_roles[*]} " == *" before "* && -z "$listperf_base" ]]; then
    echo "cmux-next-ios-sim.sh: roles=...before needs base=SHA" >&2; exit 2
  fi
fi
if [[ $((${#ui_suites[@]} + ${#ui_cold[@]})) -gt 0 && ${#kit_only[@]} -eq 0 ]]; then run_kit=0; fi
# Pure kit-only filtered run (`test only=TARGET/SUITE` with no UI/duress/net/profile/video/parity):
# CmuxMobileKit is a standalone Swift package tested in dd-test on test_udid. Skipping xcodegen,
# the Demo app build (160-280 s) and the separate launch simulator (~55 s) cuts wall time roughly
# in half and halves concurrent simulator usage (2 -> 1).
kit_only_run=0
if [[ "$mode" == test && ${#kit_only[@]} -gt 0 && $((${#ui_suites[@]} + ${#ui_cold[@]})) -eq 0 && \
  ${#duress_specs[@]} -eq 0 && ${#net_profiles[@]} -eq 0 && $ui_profile -eq 0 && $ui_video -eq 0 && \
  -z "$parity_base" && -z "$ui_products_job" ]]; then
  kit_only_run=1
fi

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$root"
# listperf needs the rig in the app it measures (ListStressRig reads
# CMUX_MOBILE_LIST_SCREEN; summarize.py reads its frame log). A tree without it
# would launch the ordinary app and time out on every case, so refuse up front.
listperf_rig=(cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileShell/ListStressRig.swift cmux-next-ios/verify/feedperf/summarize.py)
if [[ "$mode" == listperf || "$mode" == energy ]]; then
  for f in "${listperf_rig[@]}"; do
    [[ -f "$f" ]] || { echo "cmux-next-ios-sim.sh: listperf needs $f in the head; this tree has no list frame-rate rig" >&2; exit 2; }
  done
fi
if [[ "$mode" == clips ]]; then
  [[ -f "release-notes/next/clips/$clip_id.json" ]] ||
    { echo "cmux-next-ios-sim.sh: no release-notes/next/clips/$clip_id.json at $(git rev-parse HEAD)" >&2; exit 2; }
fi
out="$root/artifacts/ios-sim"
work="$root/.build/ios-sim"
# DerivedData lives beside $work, not in it, and is not wiped: on a fleet worker's warm step slot (a
# fixed checkout path; its .build survives the slot's git clean) the next step builds incrementally
# instead of from nothing. Each build first drops outputs whose binary-target headers changed
# (ios_sim_dd_guard). A fresh checkout starts it empty, as before.
#
# cmux-ci-warm-contract: swiftpm-v1
#
# The worker's warm-slot contract (hq build-fleet/internal/warmscripts): the script guards each kept
# DerivedData (xcode_binary_module_guard) before it builds, runs no `swift build` of a shared package,
# and writes the commit to .build/.cmux-ci-built-ref once the app is built (ios_sim_built), so a step
# whose tests fail keeps the build and one whose build failed or stopped leaves a cold slot.
kept_dd="$root/.build/ios-sim-dd"
rm -rf "$out" "$work"
mkdir -p "$out/screens" "$out/bench" "$work"
summary="$out/SUMMARY.md"
note() { printf '%s\n' "$*" | tee -a "$summary"; }
# ui_build_for_testing ARG...: the UI tests' build-for-testing in $dd_root/dd-ui, its output in $work/ui-build.log.
# A kept dd-ui whose precompiled modules went stale (a header changed under them: "has been modified since the
# module file ... was built", exit 65) is cleared and built ONE more time, as the Demo build in $dd is. All three
# UI build sites use it (mode ui-build, test ui='s one build, the build beside the Demo build, and the duress=,
# cold-suite and profile builds): only one had a retry, and #63553's verify at 0ddb715 failed sim 1 on the build
# beside the Demo build (no test ran). scripts/ci/tests/ios-sim-ui-build-stale-pcm.test.sh fails on
# a build-for-testing outside it.
ui_build_for_testing() {
  local s=0
  xcodebuild build-for-testing "$@" >"$work/ui-build.log" 2>&1 || s=$?
  if [[ $s -ne 0 ]] && "$root/scripts/cmux-next/stale-pcm-retry-needed.sh" "$work/ui-build.log"; then
    note "- stale precompiled modules in $dd_root/dd-ui: cleared, built again"
    bash "$root/scripts/cmux-next/clear-stale-scheme-build-state.sh" "$dd_root/dd-ui"
    s=0
    xcodebuild build-for-testing "$@" >"$work/ui-build.log" 2>&1 || s=$?
  fi
  return "$s"
}
# compile_open / compile_close: the step log's compile group (cmux-ci's STEP_COMPILE_GROUP, `::group::xcodebuild`
# with a build action). cmux-ci run leaves the time inside one out of --timeout (up to CMUX_CI_STEP_COMPILE_BUDGET,
# default 5400 s), so a cold FFI and app build no longer eats the run's own bound. Without a group the whole
# compile counted: the nightly iPhone clips 46060009038 (attempt 2) were all cancelled at --timeout 3600 s after
# an FFI cache miss (740 s), the Demo app (1118 s with the FFI) and a before app, before one clip was recorded.
compile_group=""
compile_open() { [[ -z "$compile_group" ]] || compile_close; compile_group="$1"; printf '::group::xcodebuild build (%s)\n' "$1"; }
compile_close() { [[ -z "$compile_group" ]] || { printf '::endgroup::\n'; compile_group=""; }; }

# Steps run with a per-step HOME; Homebrew tools live outside it. Appended, not
# prepended: on a fleet worker the first PATH entry is the worker's rustup shim,
# which takes the shared RUSTUP_HOME's install lock for every `rustup target add`
# and cargo auto-install. Homebrew's rustup ahead of it installed the iOS std
# targets with no lock, and concurrent simulator steps left the toolchain's
# component records disagreeing (two fleet minis, 2026-11-19:
# "detected conflict: 'lib/rustlib/aarch64-apple-ios-sim/...'" and "the 'cargo'
# binary ... is not applicable"). It also kept Homebrew's bun ahead of the pin.
export PATH="$PATH:/opt/homebrew/bin:/usr/local/bin:$HOME/.cargo/bin"

# The host-side cargo builds (cmux-duress, coord-sim) run from the checkout's root
# with --manifest-path, and rustup looks for rust-toolchain.toml from the working
# directory, not the manifest's: the pin in cmux-tui/ was never read, so a worker
# with no default toolchain failed them (2026-11-24: "rustup could not
# choose a version of cargo to run"). Name the pinned channel for every cargo here.
if [[ -z "${RUSTUP_TOOLCHAIN:-}" && -f cmux-tui/rust-toolchain.toml ]]; then
  rust_pin=$(sed -n 's/^channel *= *"\(.*\)".*/\1/p' cmux-tui/rust-toolchain.toml | head -1)
  [[ -n "$rust_pin" ]] && export RUSTUP_TOOLCHAIN="$rust_pin"
fi

# Everything this step makes outside its checkout goes away when it ends: the
# pinned xcodegen's temp dir and, once made, the simulator device set.
xcodegen_dir=""
sims=""
sim_proc_watch=""  # sim_proc_bound.py watch, once the step has its device set
launch_boot_pid=""  # background sim_create/sim_boot_and_wait for $udid overlapped with the build
ui_boot_pid=""  # background sim_create/sim_boot_and_wait for $ui_udid overlapped with launch/kit
ui_udid=""
app_zip_pid=""  # background ditto of $app overlapped with launch/kit/UI tests
app_zip_path=""
app_log_captured=0
enospc_watch=""  # ios_sim_enospc.py watch, from the trap's setup below
perf_udid=""
simctl_install_err=""  # the last `simctl install`'s stderr (simctl below), for cleanup's full-disk scan
rec_stage_dir=""       # boot-volume staging dir for handoff recordVideo on off-boot work volumes
ui_video_stage_dir=""  # boot-volume staging dir for UI test recordVideo on off-boot work volumes
ui_video_dropped_kb=""  # KB of raw ui-video.mp4 dropped once ui-video-small.mp4 succeeded
# Pack $out/evidence.zip respecting slim exclusions (`ui_slim=1`) on both normal
# completion and non-zero failure exits in cleanup(). Uses fast deflate (-1) for
# logs/text and stores already-compressed media/archives uncompressed (-n).
pack_evidence_zip() {
  local zip_exclude=(-x evidence.zip)
  if [[ "${ui_slim:-0}" == 1 ]]; then
    zip_exclude+=('*.app.zip' '*.mov' ui-video.mp4)
    (cd "$out" && {
      for pat in "${zip_exclude[@]:1}"; do
        find . -type f -name "$pat" -exec du -k {} + 2>/dev/null
      done
      if [[ -n "${ui_video_dropped_kb:-}" && ! -f ui-video.mp4 ]]; then
        printf '%s\t./ui-video.mp4\n' "$ui_video_dropped_kb"
      fi
    } | sort -rn | awk '{ printf "%d KB %s\n", $1, $2 }' > slim.txt)
  fi
  (cd "$out" && rm -f evidence.zip && zip -qr -1 -n .png:.mp4:.jpg:.jpeg:.zip:.gz evidence.zip . "${zip_exclude[@]}")
}
cleanup() {
  local result=$? enospc_line="" enospc_said=0
  if [[ -n "${launch_boot_pid:-}" ]]; then
    pkill -P "$launch_boot_pid" 2>/dev/null || true
    kill "$launch_boot_pid" 2>/dev/null || true
    wait "$launch_boot_pid" 2>/dev/null || true
    launch_boot_pid=""
  fi
  if [[ -n "${ui_boot_pid:-}" ]]; then
    pkill -P "$ui_boot_pid" 2>/dev/null || true
    kill "$ui_boot_pid" 2>/dev/null || true
    wait "$ui_boot_pid" 2>/dev/null || true
    ui_boot_pid=""
    if [[ -z "${ui_udid:-}" && -n "${work:-}" && -s "$work/ui-sim-udid" ]]; then
      ui_udid="$(cat "$work/ui-sim-udid")"
    elif [[ -z "${ui_udid:-}" && -n "${CMUX_CI_STEP_KEY:-}" ]]; then
      sim_delete_named "cmux-next-ios-sim-ui-${CMUX_CI_STEP_KEY}"
    fi
  fi
  if [[ -n "${app_zip_pid:-}" ]]; then
    pkill -P "$app_zip_pid" 2>/dev/null || true
    kill "$app_zip_pid" 2>/dev/null || true
    wait "$app_zip_pid" 2>/dev/null || true
    app_zip_pid=""
    [[ -z "${app_zip_path:-}" ]] || rm -f "$app_zip_path" 2>/dev/null || true
  fi
  if [[ -n "${sim_proc_watch:-}" ]]; then kill "$sim_proc_watch" 2>/dev/null || true; wait "$sim_proc_watch" 2>/dev/null || true; fi
  # The full-disk watch's verdict (ios_sim_enospc.py), asked before anything here frees space: the simulator set this
  # removes can be the space that ran out, and a scan after it found a disk with room (review of cmux#74521: the step
  # the watch stopped exited 143, not 75). 28: it stopped the step for a full disk (it outlives the stop and answers
  # this kill with 28); 27: a volume was nearly full at some read; else 0.
  if [[ -n "${enospc_watch:-}" ]]; then
    kill "$enospc_watch" 2>/dev/null || true
    wait "$enospc_watch" 2>/dev/null || enospc_said=$?
  fi
  local enospc_low=""; [[ "$enospc_said" != 27 ]] || enospc_low=1
  if [[ -n "${work:-}" && -s "$work/sim-proc-bound.json" ]]; then
    note "$(python3 -I scripts/ci/sim_proc_bound.py summary "$work/sim-proc-bound.json" 2>&1)" || true
    if [[ -n "${out:-}" && -d "${out:-}" ]]; then cp "$work/sim-proc-bound.json" "$out/" || true; fi
    result=1
  fi
  rm -f "${TMPDIR:-/tmp}/cmux-sim-display.$$."* 2>/dev/null || true  # sim_display's answers
  [[ -z "${rec_stage_dir:-}" ]] || rm -rf "$rec_stage_dir" 2>/dev/null || true
  [[ -z "${ui_video_stage_dir:-}" ]] || rm -rf "$ui_video_stage_dir" 2>/dev/null || true
  # A cancelled UI test profile: stop xctrace before its simulator goes.
  if [[ -n "${profile_waiter:-}" ]]; then kill "$profile_waiter" 2>/dev/null || true; fi
  if [[ -n "${profiler:-}" ]]; then stop_profiler "$profiler" 60; fi
  # The test iPhones in the default device set, when a step is cut short.
  local d
  for d in "${test_udid:-}" "${ui_udid:-}" "${perf_udid:-}"; do
    [[ -n "$d" ]] || continue
    xcrun simctl shutdown "$d" >/dev/null 2>&1 || true
    xcrun simctl delete "$d" >/dev/null 2>&1 || true
  done
  if [[ -n "$sims" ]]; then
    xcrun simctl --set "$sims" shutdown all >/dev/null 2>&1 || { [[ "$mode" != screen-proof ]] || result=1; }
    xcrun simctl --set "$sims" delete all >/dev/null 2>&1 || { [[ "$mode" != screen-proof ]] || result=1; }
    rm -rf "$sims" || { [[ "$mode" != screen-proof ]] || result=1; }
  fi
  # Attempted even when the simulator set's removal failed.
  if [[ -n "$xcodegen_dir" ]]; then rm -rf "$xcodegen_dir" || true; fi
  # listperf's base worktree (its build is under $work, which the next step's checkout clears).
  if [[ -n "${base_src:-}" ]]; then
    if [[ -d "$base_src" ]]; then
      find "$base_src" -mindepth 2 -maxdepth 2 -print0 2>/dev/null | xargs -0 -P 8 -n 8 rm -rf -- 2>/dev/null || true
      rm -rf -- "$base_src" 2>/dev/null || true
    fi
    git -C "$root" worktree prune >/dev/null 2>&1 || true
  fi
  # pair-e2e's Mac app build (its DerivedData, app included), reload.sh's
  # per-tag /tmp link to it ("/tmp/cmux-<tag>"), and the host's last-debug-log pointer as it was.
  if [[ -n "${mac_dd:-}" ]]; then
    # The tag is this run's own (a PID is in it; a reused one is its slot's, and a slot runs one step at a time), so
    # its link and state are too. The rig removes them in its own finally; this runs the same list (forget_tag) for a
    # rig cut short.
    if [[ -n "${mac_tag:-}" ]]; then
      if [[ -L "/tmp/cmux-$mac_tag" ]]; then rm -f "/tmp/cmux-$mac_tag" || true; fi
      if [[ -n "${mac_app:-}" && -d "$mac_app" ]]; then
        python3 -I scripts/ci/cmux_next_pair_e2e.py --forget-tag "$mac_app" >/dev/null 2>&1 || true
      fi
    fi
    rm -rf "$work/pair-rig" || true
    if [[ -n "${mac_tag:-}" ]] && grep -qF -- "$mac_tag" /tmp/cmux-last-debug-log-path 2>/dev/null; then
      if [[ -n "${prev_last_log:-}" ]]; then { printf '%s\n' "$prev_last_log" > /tmp/cmux-last-debug-log-path; } 2>/dev/null || true
      else rm -f /tmp/cmux-last-debug-log-path 2>/dev/null || true; fi
    fi
    # The slot's kept one (ios_pair_mac_dd.py) stays for the next run of its tree when its build passed (its key is
    # there) and the volume keeps CMUX_IOS_PAIR_MAC_DD_KEEP_MIN_GIB (50) free with it; ios-live's disk trim removes
    # it first (host.sh disk_py). Anything else goes, as every run's did.
    local mac_keep_room=""
    if [[ -n "${mac_keep_tree:-}" && "$mac_dd" == "${dd_root:-}/mac-dd" && -f "$dd_root/mac-dd.key" ]] &&
      mac_keep_room="$(python3 -I scripts/ci/ios_pair_mac_dd.py room "$mac_dd" "${CMUX_IOS_PAIR_MAC_DD_KEEP_MIN_GIB:-50}")"; then
      echo "cmux-next-ios-sim.sh: kept the Mac app's DerivedData ($mac_dd) for the next run of tree ${mac_keep_tree:0:12}" >&2
    else
      [[ -z "$mac_keep_room" ]] || echo "cmux-next-ios-sim.sh: removed the Mac app's DerivedData: $mac_keep_room" >&2
      [[ "$mac_dd" != "${dd_root:-}/mac-dd" ]] || rm -f "$dd_root/mac-dd.key"
      rm -rf "$mac_dd" || true
    fi
  fi
  # Cloud routing payloads contain machine/team/session ids; remove this exact
  # file even when SIGTERM/INT interrupts the Python leg before its finally.
  if [[ -n "${work:-}" ]]; then rm -f "$work/cloud-routing-push.json" || true; fi
  # Every run leaves evidence, a failed one most of all: a build or test that exits early used to upload
  # nothing, so "0 tests ran" or "BUILD FAILED" could not be read back (cmux-ci serves no artifact from a failed
  # step's missing zip). Copy the logs it made and zip, unless a success path already zipped.
  if [[ -n "${out:-}" && -d "${out:-}" && -n "${work:-}" ]]; then
    local log
    for log in ffi xcodegen spm-resolve build build-base build-device mac-build ui-build test ui-test; do
      if [[ -f "$work/$log.log" && ! -f "$out/$log.log" ]]; then cp "$work/$log.log" "$out/$log.log" || true; fi
    done
    if [[ "$result" -ne 0 && -f "$work/build.log" ]] && grep -q "BUILD FAILED" "$work/build.log"; then
      grep -m 5 "error:" "$work/build.log" | sed 's/^/- build error: /' | tee -a "$summary" >&2 || true
    fi
    if [[ "$mode" == release-build || "$result" -ne 0 || ! -f "$out/evidence.zip" ]]; then
      note "- exit status: $result" || true
      pack_evidence_zip || result=1
    fi
  fi
  # A full disk is the host's, never the change's verdict (2026-12-04: on a fleet mini a UI test's app install found
  # no space and xcodebuild retried it for 3490 s with no test run). A failed step exits 75, the no-verdict exit the
  # SwiftPM fetch uses, when the full-disk watch stopped it (28 above), or when its own logs or its last simctl install
  # say the disk is full (ios_sim_enospc.py FULL_DISK: "No space left on device", NSPOSIXErrorDomain code 28, the
  # installer's "not enough storage") while a volume was nearly full (27 above, or now). The controller reads 75 as no
  # verdict, and this line's "No space left on device" as the host's disk_full class (build-fleet's fleet_alerts.go
  # infraSignatures): host evidence toward holding the host. Guard: tests/test_ios_sim_enospc.py.
  if [[ "$result" -ne 0 && "$enospc_said" == 28 ]]; then
    enospc_line="the full-disk watch stopped the step (its ios_sim_enospc line above)"
  elif [[ "$result" -ne 0 && -n "${work:-}" && -d "${work:-}" ]]; then
    enospc_line="$(printf '%s\n' "${simctl_install_err:-}" | python3 -I scripts/ci/ios_sim_enospc.py scan \
      ${enospc_low:+--low} --volume "${HOME:-/}" - "$work" 2>/dev/null)" || enospc_line=""
  fi
  if [[ -n "$enospc_line" ]]; then
    note "- host fault: the disk is full (No space left on device): $enospc_line. No verdict (exit 75): run it again on a host with room" || true
    result=75
  fi
  if [[ -n "${CMUX_IOS_CLOUD_PROOF_FILE:-}" || "${CMUX_IOS_OWNER_ACCESS_PROOF:-0}" == 1 ]]; then
    python3 -I scripts/ci/cmux_next_cloud_pair_proof.py --export-out "$out" --status "$result" || result=1
  fi
  if [[ "$mode" == screen-proof ]]; then
    python3 -I scripts/ci/cmux_next_screen_sharing_proof.py --finalize-cleanup --status "$result" --sims "$sims" --out "$out" || result=1
    exit "$result"
  fi
  # An EXIT trap's return does not change the script's exit status; the full-disk verdict must be the step's.
  [[ -z "$enospc_line" ]] || exit 75
  return "$result"
}
trap cleanup EXIT
# A cancelled step gets SIGTERM: exit, so the EXIT trap cleans up.
trap 'exit 143' TERM
trap 'exit 130' INT
# The full-disk watch (cleanup above): every 5 s it reads the run's own logs ($work/*.log) and the free space of $work's
# volume and of $HOME's (the default simulator device set's), and at a full-disk line while a volume is nearly full (or
# two reads under 64 MiB free) stops the step's processes and the step (SIGTERM: exit 143, which cleanup makes 75), so
# a retry loop on a full disk (an xcodebuild app install, 3490 s) ends in seconds. It lives until cleanup asks for its
# verdict, or the step ends.
python3 -I scripts/ci/ios_sim_enospc.py watch --dir "$work" --volume "${HOME:-/}" --pid $$ &
enospc_watch=$!

# sim_create NAME DEVICE_TYPE RUNTIME [SET]: every simulator this step makes, printed as its UDID and
# shut down. On a build fleet worker that offers it, $CMUX_CI_SIM_CREATE (hq
# build-fleet/cmd/worker/sim_slim.go) makes it: slim (simslim, about a quarter of a stock
# simulator's memory) when the step declared the simulator features it needs (cmux-ci run
# --sim-features, or the controller's default for the mode) and the worker slims, checked by
# `simslim doctor --requires` before the step gets it, else stock; a slim failure is the worker's and
# gives a stock simulator, never a failed step. Without it (Blacksmith, an older worker, a local
# run) it is the stock `simctl create` it always was. Mid-step, a test that finds it needs a feature
# after all can turn it on with no reboot: "$CMUX_CI_SIMSLIM" [--set SET] enable UDID icloud,photos.
#
# A creation that fails is tried again, twice: CoreSimulator can leave a new device "allocated but
# stuck in creation state" (2026-11-16 and 17: 7 of 40 simulator steps of one lane failed so, each
# after its 3-11 min build). Before a retry, the devices of that exact name in that set are deleted:
# the step's own set, or a name with the step key in it in the default set, so never another step's.
sim_create() {
  local attempt udid
  for attempt in 1 2 3; do
    if udid="$(sim_create_once "$@")"; then
      # The simulator process bound (sim_proc_bound.py) follows every device the step makes.
      if [[ -n "${work:-}" ]]; then printf '%s\n' "$udid" >>"$work/sim-proc-udids" || true; fi
      printf '%s\n' "$udid"
      return 0
    fi
    [[ $attempt -lt 3 ]] || break
    echo "sim_create: creating $1 failed (attempt $attempt of 3); deleting what it left, then again" >&2
    sim_delete_named "$1" "${4:-}"
  done
  echo "error: sim_create: could not create $1 in 3 attempts" >&2
  return 1
}
sim_create_once() {
  local name=$1 type=$2 rt=$3 set=${4:-}
  local err out
  if [[ -n "${CMUX_CI_SIM_CREATE:-}" && -x "${CMUX_CI_SIM_CREATE}" ]]; then
    "${CMUX_CI_SIM_CREATE}" "$name" "$type" "$rt" ${set:+"$set"}
  else
    # CoreSimulatorService can keep a runtime in simctl's available list after its path has gone
    # stale ("runtime path not found"). Retry once after restarting this user's service, only when
    # no simulator process of this user is running (moved from cmux#76813).
    err="$(mktemp "${TMPDIR:-/tmp}/sim-create.XXXXXX")"
    if out="$(xcrun simctl ${set:+--set "$set"} create "$name" "$type" "$rt" 2>"$err")"; then
      cat "$err" >&2
      rm -f "$err"
      printf '%s\n' "$out"
      return 0
    fi
    cat "$err" >&2
    if ! grep -q "runtime path not found" "$err" || pgrep -u "$(id -u)" -x launchd_sim >/dev/null; then
      rm -f "$err"
      return 1
    fi
    rm -f "$err"
    ( trap '' PIPE; echo "cmux-next-ios-sim: runtime path not found with no simulator running; restarting this user's CoreSimulatorService and retrying" >&2 ) || true
    launchctl kill SIGTERM "user/$(id -u)/com.apple.CoreSimulator.CoreSimulatorService" || true
    sleep 2
    xcrun simctl ${set:+--set "$set"} create "$name" "$type" "$rt"
  fi
}
# sim_delete_named NAME [SET]: deletes every device named exactly NAME in SET (default set without one).
sim_delete_named() {
  local name=$1 set=${2:-} d
  local list=(xcrun simctl)
  [[ -z "$set" ]] || list+=(--set "$set")
  while read -r d; do
    [[ -n "$d" ]] || continue
    "${list[@]}" shutdown "$d" >/dev/null 2>&1 || true
    "${list[@]}" delete "$d" >/dev/null 2>&1 || true
  done < <("${list[@]}" list -j devices 2>/dev/null | python3 -I -c '
import json, sys
try:
    devices = json.load(sys.stdin).get("devices", {})
except ValueError:
    devices = {}
for runtime in devices.values():
    for d in runtime:
        if d.get("name") == sys.argv[1] and d.get("udid"):
            print(d["udid"])
' "$name" || true)
}
# sim_set_dir WORK MOUNT: the step's simulator device set. WORK/sims when WORK's volume (MOUNT) is the boot
# volume; else a fresh directory under $TMPDIR. TCC refuses CoreSimulatorService on another volume: a cloud Mac's
# job root is the instance store /Volumes/ephemeral0, where every `simctl --set ... create` failed EINVAL
# (2026-11-17..21; tests/test_ios_sim_set_volume.py). The EXIT trap's cleanup removes either.
sim_set_dir() {
  case "$2" in
    /|/System/Volumes/Data) mkdir -p "$1/sims" && printf '%s\n' "$1/sims" ;;
    *) local root="${CMUX_CI_SIM_SET_ROOT:-${TMPDIR:-/tmp}}"; mkdir -p "$root" && mktemp -d "${root%/}/cmux-ios-sim-sims.XXXXXX" ;;
  esac
}
# sim_preboot_ui_start NAME DEVICE_TYPE RUNTIME WORK: create + boot the UI test simulator in the
# background while the launch check (install, settle, screenshot, memory, shutdown) and any kit/logic
# tests run. Writes the UDID to WORK/ui-sim-udid immediately after sim_create so cleanup() deletes it
# on any early exit or cancel.
sim_preboot_ui_start() {
  local name=$1 type=$2 rt=$3 wdir=$4
  rm -f "$wdir/ui-sim-udid" "$wdir/ui-sim-boot.log"
  (
    local pre_udid=""
    pre_udid="$(CMUX_CI_SIM_WARM_OK=1 sim_create "$name" "$type" "$rt")" || exit $?
    printf '%s\n' "$pre_udid" >"$wdir/ui-sim-udid"
    sim_boot_and_wait "$pre_udid"
  ) >"$wdir/ui-sim-boot.log" 2>&1 &
  ui_boot_pid=$!
}
# --- end sim_create

# sim_reduce_motion UDID [SET] and reduce_motion_app_verdict LOG (reducemotion=1).
# shellcheck source-path=SCRIPTDIR source=lib/ios-sim-reduce-motion.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/ios-sim-reduce-motion.sh"
# sim_boot_and_wait [--set SET] UDID: boot a simulator and wait for bootstatus -b under a host-wide
# flock (CMUX_IOS_SIM_BOOT_LOCK_DIR, default "/tmp/cmux-ios-sim-boot.d", 1 concurrent boot) shared with scripts/ios-live/host.sh.
# Prevents 4-5 simultaneous 245-process simulator boots from driving 14-core Macs past load 900.
sim_boot_and_wait() {
  local set_dir="" udid
  if [[ "${1:-}" == "--set" ]]; then set_dir="$2"; shift 2; fi
  udid="${1:?sim_boot_and_wait UDID}"
  local slots="${CMUX_IOS_SIM_BOOT_SLOTS:-1}"
  [[ "$slots" =~ ^[1-9][0-9]?$ ]] || slots=1
  python3 -I - "${CMUX_IOS_SIM_BOOT_LOCK_DIR:-/tmp/cmux-ios-sim-boot.d}" "$slots" "${CMUX_IOS_SIM_BOOT_WAIT_S:-300}" "$set_dir" "$udid" <<'PYBOOT'
import fcntl, json, os, subprocess, sys, time
lock_dir, slots, wait_s, set_dir, udid = sys.argv[1], int(sys.argv[2]), float(sys.argv[3]), sys.argv[4], sys.argv[5]
base = ["xcrun", "simctl"] + (["--set", set_dir] if set_dir else [])
# Fast-path: if the simulator is already Booted (warm-pool lease or CMUX_CI_SIM_CREATE), confirm
# readiness without contending on the host-wide 1-slot cold-boot flock.
try:
    listed = subprocess.run(
        base + ["list", "devices", "booted", "-j"],
        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, timeout=10,
    )
    if listed.returncode == 0 and listed.stdout.strip():
        data = json.loads(listed.stdout)
        already_booted = any(
            d.get("udid") == udid and d.get("state") == "Booted"
            for devs in data.get("devices", {}).values()
            for d in devs
        )
        if already_booted:
            ready = subprocess.run(
                base + ["bootstatus", udid],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=15,
            )
            if ready.returncode == 0:
                sys.exit(0)
except (OSError, ValueError, TypeError, subprocess.SubprocessError):
    pass
old_umask = os.umask(0)
try:
    os.makedirs(lock_dir, mode=0o1777, exist_ok=True)
    try: os.chmod(lock_dir, 0o1777)
    except OSError: pass
finally:
    os.umask(old_umask)
t0 = time.monotonic()
held = None
warned = False
while held is None:
    for i in range(1, slots + 1):
        path = os.path.join(lock_dir, f"boot.{i}.lock")
        old_u = os.umask(0)
        try:
            fd = os.open(path, os.O_RDWR | os.O_CREAT, 0o666)
        except OSError:
            continue
        finally:
            os.umask(old_u)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            held = fd
            break
        except OSError:
            os.close(fd)
    if held is not None:
        break
    if time.monotonic() - t0 >= wait_s:
        sys.stderr.write(f"cmux-next-ios-sim.sh: sim boot lock wait exceeded {int(wait_s)}s; proceeding\n")
        sys.stderr.flush()
        break
    if not warned:
        sys.stderr.write(f"cmux-next-ios-sim.sh: waiting for host simulator boot slot (max {slots} concurrent)\n")
        sys.stderr.flush()
        warned = True
    time.sleep(1.0)
try:
    subprocess.run(base + ["boot", udid], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    rc = subprocess.run(base + ["bootstatus", udid, "-b"], stdout=subprocess.DEVNULL).returncode
finally:
    if held is not None:
        try: os.close(held)
        except OSError: pass
sys.exit(rc)
PYBOOT
}

# sim_boot_reduce_motion UDID WHAT: boots a default-set simulator (unless booted) and turns Reduce Motion on.
sim_boot_reduce_motion() {
  local value
  sim_boot_and_wait "$1"
  value="$(sim_reduce_motion "$1")" || {
    note "- reduce motion ($2 simulator): FAIL: ReduceMotionEnabled read back in the simulator: '$value'"; exit 3; }
  note "- reduce motion ($2 simulator): on, ReduceMotionEnabled read back in the simulator: $value"
}

# sim_prime_appearance UDID [LOOK] [SET]: two real `simctl ui` changes, so XCUIDevice.shared.appearance works.
# shellcheck source-path=SCRIPTDIR source=lib/ios-sim-appearance.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/ios-sim-appearance.sh"
# sim_skip_keyboard_intro UDID [SET]: marks the keyboard's slide-to-type card as shown, so it never covers keys.
# shellcheck source-path=SCRIPTDIR source=lib/ios-sim-keyboard.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/ios-sim-keyboard.sh"
# sim_boot_appearance UDID WHAT: boots a default-set simulator (unless booted) and primes its appearance, ending
# light (a new iPhone's look), before any UI test: without it a test's `XCUIDevice.shared.appearance = .dark`
# reads back dark while the app and every screenshot stay light (lib/ios-sim-appearance.sh). Lasts across reboots.
sim_boot_appearance() {
  local value
  sim_boot_and_wait "$1"
  if value="$(sim_prime_appearance "$1" light)"; then
    note "- appearance ($2 simulator): primed for XCUIDevice.appearance, simctl reads $value"
  else
    note "- appearance ($2 simulator): WARNING: the prime did not take (simctl reads '$value'); a test's XCUIDevice.appearance may not change the screen"
  fi
  if value="$(sim_skip_keyboard_intro "$1")"; then
    note "- keyboard ($2 simulator): slide-to-type intro marked shown, $sim_keyboard_intro_key reads $value"
  else
    note "- keyboard ($2 simulator): WARNING: $sim_keyboard_intro_key reads '$value'; the \"Speed up your typing\" card may cover the keyboard"
  fi
}

# xcodegen: a pinned release, checksum-verified, in a temp dir of this step's
# own, never the host's (one cloud Mac has none, and the fleet's AWS Macs are not
# provisioned by hand). Bump the version and the zip's sha256 together.
xcodegen_version=2.46.0
xcodegen_sha256=4d9e34b62172d645eed6457cac13fc222569974098ef4ee9c3368bedf0196806
# The helper caches per host, authenticates when a token or gh is there, and verifies the sha256.
# A consumer of prebuilt test products never generates or compiles the project.
if [[ -z "$ui_products_job" ]]; then
  xcodegen_dir="$(mktemp -d "${TMPDIR:-/tmp}/cmux-next-ios-sim-xcodegen.XXXXXX")"
  xcodegen="$(bash "$(dirname "${BASH_SOURCE[0]}")/fetch-xcodegen.sh" "$xcodegen_version" "$xcodegen_sha256" "$xcodegen_dir")" || exit 3
  [[ -x "$xcodegen" ]] || exit 3
fi
if [[ -z "${DEVELOPER_DIR:-}" ]]; then
  if [[ -n "${CMUX_CI_XCODE_APP:-}" ]]; then
    export DEVELOPER_DIR="$CMUX_CI_XCODE_APP/Contents/Developer"
  else
    major="$(sw_vers -productVersion | cut -d. -f1)"
    pin="$(awk -v m="$major" '$1 == m { print $2 }' scripts/ci/xcode-pins.txt)"
    export DEVELOPER_DIR="/Applications/Xcode_${pin}.app/Contents/Developer"
  fi
fi
[[ -d "$DEVELOPER_DIR" ]] || { echo "error: no Xcode at $DEVELOPER_DIR" >&2; exit 3; }
# The simulator runtime and iPhone, chosen before anything is built: the runtime the fleet declares
# (CMUX_CI_IOS_SIM_RUNTIME, set by the build fleet's controller), else the newest (ios_sim_runtime.py).
# A host without the declared runtime fails here, with the runtimes it has.
if [[ "$mode" != release-build && "$mode" != ui-build ]]; then
  phone_class=()
  if [[ "$appstore" == 1 ]]; then phone_class=(--phone-class appstore-6.9); fi
  sim_choice="$(xcrun simctl list -j runtimes devicetypes |
    python3 -I scripts/ci/ios_sim_runtime.py --with-name ${phone_class[@]+"${phone_class[@]}"} ${sim_device:+--device "$sim_device"})" || exit 3
  read -r runtime device_type device_name < <(printf '%s\n' "$sim_choice")
  echo "cmux-next-ios-sim.sh: simulator device type: $device_name ($device_type)${sim_device:+, from device=$sim_device}"
  # The step's iPhone is made before anything is built (booted after the build), so a creation that
  # cannot succeed fails the step in seconds, not after the build.
  sims="$(sim_set_dir "$work" "$(df -P "$work" | awk 'NR==2 {print $6}')")"
  rm -f "$work/sim-proc-udids" "$work/sim-proc-bound.json"  # a kept work dir's, from another step
  sim_name=cmux-next-ios-sim
  if [[ "$mode" == screen-proof ]]; then
    sim_name="screen-proof-$(python3 -c 'import secrets; print(secrets.token_hex(8))')"
  fi
  udid=""
  # A bound on the processes the step's simulators run (CMUX_SIM_PROC_CAP, default 400; a healthy app runs under
  # 60): on 2026-12-01 one UI-test simulator held about 6,600 WebContent processes and used up its macOS user's
  # process limit, so every other job of that user on the Mac failed to fork. Past the bound the device is shut
  # down and the step fails with the top processes (cleanup's summary row). Guard: tests/test_sim_proc_bound.py.
  python3 -I scripts/ci/sim_proc_bound.py watch --set-dir "$sims" --udids "$work/sim-proc-udids" \
    --cap "${CMUX_SIM_PROC_CAP:-400}" --report "$work/sim-proc-bound.json" >/dev/null 2>&1 &
  sim_proc_watch=$!
  # Overlap the launch-check simulator creation+slim+boot with FFI + xcodegen + xcodebuild:
  # on fleet workers CMUX_CI_SIM_CREATE clones, slims 173 services, and boots the simulator
  # synchronously (30-60 s), so running sim_create inside launch_boot_pid hides the full
  # slim+boot behind the build. Without CMUX_CI_SIM_CREATE, sim_create is a fast xcrun create
  # and only sim_boot_and_wait runs in the background. cleanup() stops launch_boot_pid before
  # tearing down $sims.
  launch_sim_create_once() {
    udid="$(sim_create "$sim_name" "$device_type" "$runtime" "$sims")"
  }
  if [[ $kit_only_run -eq 0 ]]; then
    if [[ -n "${CMUX_CI_SIM_CREATE:-}" && -x "${CMUX_CI_SIM_CREATE}" && "${CMUX_IOS_SIM_PREBOOT_LAUNCH:-1}" != 0 ]]; then
      rm -f "$work/launch-sim-udid"
      (
        launch_sim_create_once || exit $?
        printf '%s\n' "$udid" >"$work/launch-sim-udid"
        sim_boot_and_wait --set "$sims" "$udid"
      ) >"$work/launch-sim-boot.log" 2>&1 &
      launch_boot_pid=$!
    else
      launch_sim_create_once
      if [[ -n "$udid" && "${CMUX_IOS_SIM_PREBOOT_LAUNCH:-1}" != 0 ]]; then
        sim_boot_and_wait --set "$sims" "$udid" >"$work/launch-sim-boot.log" 2>&1 &
        launch_boot_pid=$!
      fi
    fi
  fi
fi
# --- sim_io_stage
# sim_path_on_boot_volume PATH: 0 when PATH (or its nearest existing ancestor) sits on the boot
# volume (/ or /System/Volumes/Data); non-zero on an external volume such as /Volumes/ephemeral0
# (or a scratch sparse image mounted from one), where macOS TCC SystemPolicyRemovableVolumes
# denies CoreSimulatorService file writes (NSCocoaErrorDomain 513 / EPERM).
sim_path_on_boot_volume() {
  local cur="${1:-}" parent="" mount=""
  while [[ -n "$cur" && ! -e "$cur" ]]; do
    parent="$(dirname "$cur")"
    [[ "$parent" != "$cur" ]] || break
    cur="$parent"
  done
  [[ -e "$cur" ]] || return 1
  mount="$(df -P "$cur" 2>/dev/null | awk 'NR==2 {print $6}')"
  case "$mount" in
    /|/System/Volumes/Data) return 0 ;;
    *) return 1 ;;
  esac
}
# sim_io_root: a boot-volume directory where CoreSimulatorService can write `simctl io` outputs
# (screenshot, recordVideo) before the shell user moves them into an external work volume.
sim_io_root() {
  if [[ -n "${CMUX_CI_SIM_SET_ROOT:-}" ]]; then
    printf '%s\n' "$CMUX_CI_SIM_SET_ROOT"
    return
  fi
  local t="${TMPDIR:-/tmp}"
  if sim_path_on_boot_volume "$t"; then
    printf '%s\n' "$t"
  else
    printf '%s\n' "/tmp"
  fi
}
# A device type with two displays (iPhone Duo, the iOS 27.2 runtime's fallback phone) refuses
# `io UDID screenshot` and `recordVideo` with "Cannot choose between 2 displays" (exit 22) unless
# --display names one. sim_display prints the primary's flag for a device that has two (once per
# device and set, then cached), else nothing: every screenshot and recording here means the primary.
sim_display() {  # UDID [SET]
  # The answer is kept in a file named for this script's pid ($$ is the same in every subshell, and
  # most calls run in one) and only once known: a probe of a device not yet booted keeps nothing.
  local cache="${TMPDIR:-/tmp}/cmux-sim-display.$$.$1" io_root probe err display=""
  if [[ ! -f "$cache" ]]; then
    io_root="$(sim_io_root)"
    mkdir -p "$io_root"
    probe="$(mktemp "${io_root%/}/sim-display.XXXXXX")"
    if err="$(xcrun simctl ${2:+--set "$2"} io "$1" screenshot "$probe.png" 2>&1 >/dev/null)"; then
      : >"$cache"
    else
      display="$(sed -n 's/^ *--display=\([0-9][0-9]*\) .*(primary).*/\1/p' < <(printf '%s\n' "$err") | head -n 1)"
      [[ -z "$display" ]] || printf -- '--display=%s' "$display" >"$cache"
    fi
    rm -f "$probe" "$probe.png"
  fi
  [[ ! -f "$cache" ]] || cat "$cache"
}
simctl() {
  if [[ "${1-}" == io && "${3-}" == screenshot && $# -ge 4 ]]; then
    local display="" dest="${@: -1}"
    if [[ " $* " != *" --display"* ]]; then
      display="$(sim_display "$2" "$sims")"
    fi
    if ! sim_path_on_boot_volume "$(dirname "$dest")"; then
      local io_root stage_dir stage ext="" rc=0
      local -a extra=()
      if (( $# > 4 )); then extra=("${@:4:$(( $# - 4 ))}"); fi
      io_root="$(sim_io_root)"
      mkdir -p "$io_root"
      stage_dir="$(mktemp -d "${io_root%/}/cmux-sim-io.XXXXXX")"
      case "${dest##*/}" in *.*) ext=".${dest##*.}" ;; esac
      stage="$stage_dir/capture$ext"
      xcrun simctl --set "$sims" io "$2" screenshot ${display:+"$display"} ${extra[@]+"${extra[@]}"} "$stage" || rc=$?
      if [[ $rc -eq 0 && -f "$stage" ]]; then
        mkdir -p "$(dirname "$dest")"
        mv -f "$stage" "$dest" || rc=$?
      fi
      rm -rf "$stage_dir"
      return "$rc"
    fi
    xcrun simctl --set "$sims" io "$2" screenshot ${display:+"$display"} "${@:4}"
    return
  fi
  if [[ "${1-}" == io && "${3-}" == recordVideo && " $* " != *" --display"* ]]; then
    local display
    display="$(sim_display "$2" "$sims")"
    xcrun simctl --set "$sims" io "$2" "$3" ${display:+"$display"} "${@:4}"
    return
  fi
  if [[ "${1-}" == install ]]; then
    # Its stderr is kept for cleanup's full-disk scan ("App installation failed" for storage), in memory: a file in
    # $work could not be written on the full disk it is there to name.
    local status=0
    simctl_install_err="$(xcrun simctl --set "$sims" "$@" 2>&1 >/dev/null)" || status=$?
    [[ -z "$simctl_install_err" ]] || printf '%s\n' "$simctl_install_err" >&2
    return "$status"
  fi
  xcrun simctl --set "$sims" "$@"
}
# --- end sim_io_stage

note "# cmux-next-ios simulator step ($mode)"
note ""
note "- commit: $(git rev-parse HEAD)"
note "- host: $(hostname -s), $(sysctl -n machdep.cpu.brand_string), $(sysctl -n hw.ncpu) cores, macOS $(sw_vers -productVersion)"
xcode_identity="$(xcodebuild -version | tr '\n' ' ')"
note "- Xcode: $xcode_identity"
if [[ $kit_only_run -eq 1 ]]; then
  note "- xcodegen: skipped (kit-only run)"
elif [[ -z "$ui_products_job" ]]; then
  note "- xcodegen: $xcodegen_version (pinned, sha256 verified)"
else
  note "- xcodegen: skipped (prebuilt UI products)"
fi
# --- UI products from a ui-build step (test ui=... products=JOB) ------------
# The worker checks the artifact digest. The consumer checks the build identity and exact
# xctestrun before extracting the products. It still runs the ordinary isolated launch check.
ui_xctestrun=""
if [[ -n "$ui_products_job" ]]; then
  t0=$SECONDS
  dd_root="${CMUX_DERIVED_DATA_SLOT:-$kept_dd}"
  mkdir -p "$work/ui-products"
  unzip -q -o "$CMUX_CI_UI_PRODUCTS" ui-build.json -d "$work/ui-products" ||
    { echo "error: the ui-products input has no ui-build.json" >&2; exit 3; }
  descriptor="$(python3 -I - "$work/ui-products/ui-build.json" "$(git rev-parse HEAD)" "$ui_config" "$xcode_identity" <<'PY'
import json, re, sys
with open(sys.argv[1]) as f:
    info = json.load(f)
if (info.get("schema"), info.get("sha"), info.get("config"), info.get("xcode")) != ("cmux.ios-ui-build.v2", *sys.argv[2:]):
    raise SystemExit("error: UI products build identity mismatch (schema, source, configuration or Xcode)")
name = info.get("xctestrun")
if not isinstance(name, str) or not re.fullmatch(r"[A-Za-z0-9_.-]*iphonesimulator[A-Za-z0-9_.-]*\.xctestrun", name):
    raise SystemExit("error: invalid UI products xctestrun name")
print(name)
PY
)" || exit 3
  unzip -q -o "$CMUX_CI_UI_PRODUCTS" ui-products.tar.gz -d "$work/ui-products" ||
    { echo "error: the ui-products input has no ui-products.tar.gz" >&2; exit 3; }
  if command -v pigz >/dev/null 2>&1; then
    pigz -dc "$work/ui-products/ui-products.tar.gz" | tar -xf - -C "$work/ui-products"
  else
    tar -xzf "$work/ui-products/ui-products.tar.gz" -C "$work/ui-products"
  fi
  rm -f "$work/ui-products/ui-products.tar.gz"
  ui_xctestrun="$work/ui-products/Products/$descriptor"
  [[ -f "$ui_xctestrun" ]] || { echo "error: products $ui_products_job hold no declared .xctestrun" >&2; exit 3; }
  configuration="$ui_config"
  app="$work/ui-products/Products/$configuration-iphonesimulator/CmuxMobileApp.app"
  bundle_id="$(python3 -I -c 'import plistlib,sys; v=plistlib.load(open(sys.argv[1], "rb"))["CFBundleIdentifier"]; assert isinstance(v, str) and v; print(v)' "$app/Info.plist")" || exit 3
  ui_prebuild_status=0
  note "- UI products: ui-build job $ui_products_job ($ui_config), restored in $((SECONDS - t0)) s; no build on this host"
fi
# ios_sim_seed_source_packages TARGET_DD: on APFS (macOS), copy-on-write clone a populated sibling
# DerivedData's SourcePackages into a cold TARGET_DD before package resolution. On fleet Macs a single
# warm slot keeps dd, dd-ui, dd-test, dd-device and dd-base (~3.9 GiB of SourcePackages each): cloning
# shares blocks (0 extra disk space), keeps each DerivedData's workspace-state.json isolated for parallel
# builds, and lets xcode_binary_module_guard resolve offline (-skipPackageUpdates) on the first build.
ios_sim_seed_source_packages() {
  local target_dd="$1" donor stage=""
  [[ "${CMUX_IOS_SIM_COW_SEED_SPM:-1}" != 0 ]] || return 0
  [[ "$(uname -s)" == Darwin ]] || return 0
  [[ ! -d "$target_dd/SourcePackages/repositories" ]] || return 0
  for donor in "$dd_root/dd" "$dd_root/dd-ui" "$dd_root/dd-test" "$dd_root/dd-device" "$dd_root/dd-base"; do
    [[ "$donor" != "$target_dd" ]] || continue
    if [[ -d "$donor/SourcePackages/repositories" ]] && [[ -n "$(ls -A "$donor/SourcePackages/repositories" 2>/dev/null)" ]]; then
      mkdir -p "$target_dd"
      stage="$target_dd/.SourcePackages.seed.$$"
      rm -rf "$stage"
      if cp -cR "$donor/SourcePackages" "$stage" 2>/dev/null; then
        rm -rf "$target_dd/SourcePackages"
        if mv "$stage" "$target_dd/SourcePackages" 2>/dev/null; then
          note "- SourcePackages: APFS CoW-seeded ${target_dd##*/} from ${donor##*/}"
          return 0
        fi
      fi
      rm -rf "$stage" 2>/dev/null || true
      return 0
    fi
  done
  return 0
}
# ios_sim_compilation_cache_settings TARGET_DD [REPO_ROOT]: populate sim_cache_settings with headless
# Xcode index-store disable + compilation cache settings (managed fleet CAS with prefix mapping via
# scripts/ci/fleet-compilation-cache.sh, falling back to $root/.build/compilation-cache). Matches
# device_app_xcodebuild so simulator app, UI-test, kit-test and base-app builds share cached Swift/Clang
# units across DerivedData directories, warm slots and hosts. CMUX_IOS_SIM_COMPILATION_CACHE=0 disables.
ios_sim_compilation_cache_settings() {
  local target_dd="$1" repo_root="${2:-$root}" setting
  sim_cache_settings=()
  if [[ "${CMUX_IOS_SIM_INDEX_STORE:-0}" != 1 ]]; then
    sim_cache_settings+=(COMPILER_INDEX_STORE_ENABLE=NO)
  fi
  if [[ "${CMUX_IOS_SIM_COMPILATION_CACHE:-1}" != 0 && -f "$root/scripts/ci/fleet-compilation-cache.sh" ]]; then
    sim_cache_settings+=(COMPILATION_CACHE_ENABLE_CACHING=YES COMPILATION_CACHE_LIMIT_SIZE=3221225472)
    while IFS= read -r setting; do
      [[ -z "$setting" ]] || sim_cache_settings+=("$setting")
    done < <(CMUX_FLEET_CAS_REPO_ROOT="$repo_root" CMUX_FLEET_CAS_DERIVED_DATA="$target_dd" \
      bash "$root/scripts/ci/fleet-compilation-cache.sh")
    [[ " ${sim_cache_settings[*]} " == *" COMPILATION_CACHE_CAS_PATH="* ]] ||
      sim_cache_settings+=(COMPILATION_CACHE_CAS_PATH="$root/.build/compilation-cache")
  fi
}
# ios_sim_keep_source_paths: drop the prefix maps from sim_cache_settings and turn project mapping off, for
# the CmuxMobileKit test build. With SWIFT_ENABLE_PROJECT_PREFIX_MAPPING the package's own directory compiles as
# /^src (and the checkout root as /^repo through *_OTHER_PREFIX_MAPPINGS), so #filePath in a test is
# "/^src/Tests/..." and every test that reads the package's sources from beside its own file failed with "no such
# file" (step d78055fe, 2026-12-15: 16 of 19 failures, e.g. NSFilePath=/^src/Sources/CmuxMobileWorkspaces/
# WorkspaceScreen.swift). The cache stays on: the kit build still hits at the same checkout and DerivedData path
# (a warm slot), only not across paths. Guard: tests/test_ios_sim_compilation_cache.py.
ios_sim_keep_source_paths() {
  local kept=() setting
  for setting in ${sim_cache_settings[@]+"${sim_cache_settings[@]}"}; do
    case "$setting" in
      SWIFT_ENABLE_PROJECT_PREFIX_MAPPING=*|CLANG_ENABLE_PROJECT_PREFIX_MAPPING=*) ;;
      SWIFT_OTHER_PREFIX_MAPPINGS=*|CLANG_OTHER_PREFIX_MAPPINGS=*) ;;
      *) kept+=("$setting") ;;
    esac
  done
  kept+=(SWIFT_ENABLE_PROJECT_PREFIX_MAPPING=NO CLANG_ENABLE_PROJECT_PREFIX_MAPPING=NO)
  sim_cache_settings=("${kept[@]}")
}
# ios_sim_dd_guard DIR: a kept DerivedData builds cold when a binary target's headers changed since its
# last build (xcode_binary_module_guard, as check-release-compile.sh does). A fetch that failed on every
# try is infrastructure: exit 75, no verdict.
ios_sim_dd_guard() {
  local rc=0
  ios_sim_seed_source_packages "$1"
  xcode_binary_module_guard "$root" "$1" -project cmux-next-ios/CmuxMobileApp.xcodeproj -scheme CmuxMobileApp || rc=$?
  [[ $rc -ne 75 ]] || { note "- SwiftPM packages did not resolve on any try: no build ran (exit 75, rerun the step)"; exit 75; }
  ios_sim_dd_prune_embedded "$1"
  [[ -d "$1/Build" ]] && note "- DerivedData: kept in $1 (incremental)" || note "- DerivedData: empty in $1 (cold)"
}
# ios_sim_dd_prune_embedded DIR: a kept DerivedData's apps lose their embedded extensions before a build, so
# the build embeds exactly this project's: an extension another branch built (a target this head lacks) stays in
# the app's PlugIns otherwise, and `simctl install` refuses its bundle id (ios-dd-prune-embedded.sh).
ios_sim_dd_prune_embedded() {
  local line
  while IFS= read -r line; do note "- $line"; done < <(bash scripts/ci/ios-dd-prune-embedded.sh "$1")
}
# ios_sim_built: the app built at this commit; the worker keeps this step's .build (see the contract above).
ios_sim_built() { git rev-parse HEAD >"$root/.build/.cmux-ci-built-ref" 2>/dev/null || true; }
if [[ -z "$ui_products_job" ]]; then  # compile only if products were not supplied

# --- Build ------------------------------------------------------------------
t0=$SECONDS
compile_open "FFI, xcodegen and the apps"
# The FFI comes from the worker's source-keyed cache when an earlier step built the same
# inputs with the same toolchain (scripts/ci/ios_ffi_cache.py: key, verified restore). A
# miss builds it and publishes it under its own key for the next step with the same inputs,
# a branch's build as well as a landed one (the probe beside the build only records which). The cache never fails the
# step: a miss or no key builds. Everything else (a key command that failed, a failed probe or
# store, a helper error) is a warning in the log and SUMMARY.md, then the step builds. A miss builds
# in one of the worker's warm cargo target dirs (ios_ffi_cache.py build), so it recompiles only the
# path crates, not every registry crate. (A listperf base build below runs its own commit's script,
# which may predate CARGO_TARGET_DIR, so it builds in its checkout.)
ffi_cache=(python3 -I scripts/ci/ios_ffi_cache.py)
ffi_log="$work/ffi-cache.log"
: >"$ffi_log"
ffi_warn() {
  echo "warning: ios-ffi cache: $1 (exit $2); building the FFI" >&2
  tail -20 "$ffi_log" >&2 || true
  note "- FFI cache warning: $1 (exit $2)"
}
ffi_key="" ffi_rc=0
ffi_key="$("${ffi_cache[@]}" key "$root" "$work/ffi-inputs.json" 2>>"$ffi_log")" || ffi_rc=$?
if [[ $ffi_rc -ne 0 ]]; then
  [[ $ffi_rc -eq 3 ]] || ffi_warn "key failed" "$ffi_rc"
  ffi_key=""
elif ! [[ "$ffi_key" =~ ^[0-9a-f]{64}$ ]]; then
  ffi_warn "key printed '${ffi_key:0:80}', not a sha256" 0
  ffi_key=""
fi
ffi_xcf=cmux-next-ios/CmuxMobileKit/Frameworks/CmuxMobileLinkFFI.xcframework
ffi_swift=cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileLinkFFI/CmuxMobileLinkFFI.swift
ffi_how=""
if [[ -n "$ffi_key" ]]; then
  ffi_rc=0
  # With the inputs, a miss claims the key at the controller, or waits for the step that claimed it (one build per key).
  "${ffi_cache[@]}" restore "$root" "$ffi_key" "$work/ffi-inputs.json" >>"$ffi_log" 2>&1 || ffi_rc=$?
  if [[ $ffi_rc -eq 0 && -f "$ffi_xcf/Info.plist" && -s "$ffi_swift" ]]; then
    ffi_how="cache hit ${ffi_key:0:12}"
  elif [[ $ffi_rc -eq 0 ]]; then
    ffi_warn "restore reported a hit but left no $ffi_xcf/Info.plist" 0
  elif [[ $ffi_rc -ne 1 ]]; then
    ffi_warn "restore failed" "$ffi_rc"
  fi
fi
if [[ -z "$ffi_how" ]]; then
  ffi_probe=""
  if [[ -n "$ffi_key" ]]; then
    "${ffi_cache[@]}" probe "$work/ffi-inputs.json" "$work/ffi-tip.json" >>"$ffi_log" 2>&1 &
    ffi_probe=$!
  fi
  ffi_build=(bash cmux-next-ios/rust/scripts/build-xcframework.sh)
  rm -f "$work/ffi-build.rc"
  ffi_rc=0
  JOBS="${JOBS:-8}" "${ffi_cache[@]}" build "$root" "$work/ffi-build.rc" "${ffi_build[@]}" >"$work/ffi.log" 2>&1 || ffi_rc=$?
  if [[ -f "$work/ffi-build.rc" ]]; then
    ffi_rc="$(cat "$work/ffi-build.rc")"
  else
    ffi_warn "warm build helper failed before the build" "$ffi_rc"
    ffi_rc=0
    JOBS="${JOBS:-8}" "${ffi_build[@]}" >"$work/ffi.log" 2>&1 || ffi_rc=$?
  fi
  [[ "$ffi_rc" == 0 ]] || {
    tail -60 "$work/ffi.log"; echo "error: CmuxMobileLinkFFI.xcframework build failed" >&2; exit 1; }
  ffi_how="built"
  if [[ -n "$ffi_probe" ]]; then
    ffi_how="built, cache miss ${ffi_key:0:12}"
    ffi_rc=0
    wait "$ffi_probe" || ffi_rc=$?
    if [[ $ffi_rc -ne 0 ]]; then
      ffi_warn "probe of the feat-cmux-next tip failed, stored as a branch build" "$ffi_rc"
      rm -f "$work/ffi-tip.json"
    fi
    "${ffi_cache[@]}" store "$root" "$work/ffi-inputs.json" "$work/ffi-tip.json" >>"$ffi_log" 2>&1 || {
      ffi_rc=$?; ffi_warn "store failed" "$ffi_rc"; }
  fi
fi
grep -h '^ios-ffi cache:' "$ffi_log" || true
grep -h '^ios-ffi target:' "$work/ffi.log" 2>/dev/null | sed 's/^/- /' | tee -a "$summary" || true
note "- FFI: $((SECONDS - t0)) s ($ffi_how)"
# A runner with the glaeda disk registry exports CMUX_DERIVED_DATA_SLOT: its per-stream DerivedData root.
dd_root="${CMUX_DERIVED_DATA_SLOT:-$kept_dd}"
dd="$dd_root/dd"
# shellcheck source=scripts/ci/swiftpm-binary-module-guard.sh
source "$(dirname "${BASH_SOURCE[0]}")/swiftpm-binary-module-guard.sh"
if [[ -f "$root/.build/.cmux-ci-built-ref" ]]; then
  note "- DerivedData last built at $(cut -c1-12 "$root/.build/.cmux-ci-built-ref")"
fi
ui_prebuild_pid="" ui_prebuild_t0=0 ui_one_build=0
if [[ $kit_only_run -eq 1 ]]; then
  note "- kit-only: skipped xcodegen, Demo app build and launch simulator (CmuxMobileKit tests only)"
else
(cd cmux-next-ios && "$xcodegen" generate -q) >"$work/xcodegen.log" 2>&1 || {
  cat "$work/xcodegen.log"; echo "error: xcodegen failed" >&2; exit 1; }
if [[ "$mode" == ui-build ]]; then
  # The same build-for-testing as test ui='s prebuild below, alone, and its products as the artifact.
  ui_build_args=(-project cmux-next-ios/CmuxMobileApp.xcodeproj -scheme CmuxMobileApp -configuration "$ui_config"
    -destination 'generic/platform=iOS Simulator' -enableCodeCoverage NO -derivedDataPath "$dd_root/dd-ui"
    CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= CMUX_MOBILE_APPLE_SIGN_IN=YES
    ARCHS=arm64 ONLY_ACTIVE_ARCH=YES -quiet)
  [[ "$ui_config" != Demo ]] || ui_build_args+=('SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) DEBUG CMUX_MOBILE_DEMO')
  ios_sim_compilation_cache_settings "$dd_root/dd-ui"
  ui_build_args+=(${sim_cache_settings[@]+"${sim_cache_settings[@]}"})
  ffi_s=$((SECONDS - t0))
  ios_sim_dd_guard "$dd_root/dd-ui"
  # Keep incremental compilation products, but make the test descriptor generation-specific.
  products="$dd_root/dd-ui/Build/Products"
  rm -f "$products/"*iphonesimulator*.xctestrun
  ui_t0=$SECONDS
  status=0
  ui_build_for_testing "${ui_build_args[@]}" || status=$?
  cp "$work/ui-build.log" "$out/ui-build.log" 2>/dev/null || true
  [[ $status -eq 0 ]] || { tail -40 "$work/ui-build.log"; note "- UI test build: exit $status"; exit 1; }
  ios_sim_built
  xcodebuild_s=$((SECONDS - ui_t0))
  ui_descriptors=("$products/"*iphonesimulator*.xctestrun)
  [[ ${#ui_descriptors[@]} -eq 1 && -f "${ui_descriptors[0]}" ]] ||
    { echo "error: build-for-testing must leave exactly one .xctestrun in $products" >&2; exit 1; }
  descriptor="${ui_descriptors[0]##*/}"
  [[ -d "$products/$ui_config-iphonesimulator/CmuxMobileApp.app" ]] ||
    { echo "error: build-for-testing left no $ui_config simulator app" >&2; exit 1; }
  pack_t0=$SECONDS
  if command -v pigz >/dev/null 2>&1; then
    tar -cf - -C "$dd_root/dd-ui/Build" Products | pigz -1 >"$out/ui-products.tar.gz"
  else
    GZIP=-1 tar -czf "$out/ui-products.tar.gz" -C "$dd_root/dd-ui/Build" Products
  fi
  pack_s=$((SECONDS - pack_t0))
  build_s=$((SECONDS - t0))
  python3 -I - "$(git rev-parse HEAD)" "$ui_config" "$(hostname -s)" "$xcode_identity" "$descriptor" \
    "$build_s" "$ffi_s" "$xcodebuild_s" "$pack_s" "$(stat -f %z "$out/ui-products.tar.gz")" >"$out/ui-build.json" <<'PY'
import json, sys
sha, config, host, xcode, descriptor, *numbers = sys.argv[1:]
print(json.dumps(dict(schema="cmux.ios-ui-build.v2", sha=sha, config=config, host=host,
                      xcode=xcode, xctestrun=descriptor,
                      **dict(zip(("build_seconds", "ffi_xcodegen_seconds", "build_for_testing_seconds",
                                  "pack_seconds", "bytes"), map(int, numbers))))))
PY
  note "- ui-build ($ui_config): $build_s s (FFI + xcodegen $ffi_s s, build-for-testing $xcodebuild_s s, pack $pack_s s), ui-products.tar.gz $(du -h "$out/ui-products.tar.gz" | cut -f1)"
  (cd "$out" && rm -f evidence.zip && zip -qr -1 -n .png:.mp4:.jpg:.jpeg:.zip:.gz evidence.zip . -x evidence.zip)
  cat "$summary"
  exit 0
fi
# Demo builds the Swift packages as Release (no DEBUG), so the flood benchmark
# and terminal demo would be missing; the command-line conditions reach the
# packages too (verify/terminal-flood.md, Reproducing).
configuration=Demo
build_settings=('SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) DEBUG CMUX_MOBILE_DEMO')
if [[ "$mode" == release-build ]]; then
  configuration=Release
  build_settings=(CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO)
  # sign=adhoc: the command's CODE_SIGN_IDENTITY=- signs it, with the simulator entitlements linked in.
  [[ "$release_sign" == adhoc ]] && build_settings=()
fi
if [[ "$mode" == handoff && -n "$handoff_nightly" ]]; then
  # The NIGHTLY attach: the untagged cmux Dev app, no dev tag, so no build space.
  build_settings+=("CMUX_MOBILE_TAG=.dev" "CMUX_MOBILE_DISPLAY_NAME=cmux Dev" "CMUX_MOBILE_SOURCE_COMMIT=$(git rev-parse HEAD)")
elif [[ "$mode" == handoff ]]; then
  # The task's own install beside every other build: its bundle id, home-screen name and commit, and
  # its tag's cloud data space (Info.plist CmuxMobileDevTag, `X-Cmux-Build-Space: dev:<tag>`), the space
  # its same-tag Mac app's hostd registers in. project.yml sets CMUX_MOBILE_DEV_TAG only for Debug: a
  # shared Demo build (demo-build.sh) stays in the default space, and only the hand-off's Demo build gets
  # one. The tag is already a slug (checked above), so the space is `dev:<tag>` as the Mac's is.
  build_settings+=("CMUX_MOBILE_TAG=.$handoff_tag" "CMUX_MOBILE_DEV_TAG=.$handoff_tag" "CMUX_MOBILE_DISPLAY_NAME=cmux $handoff_tag"
    "CMUX_MOBILE_SOURCE_COMMIT=$(git rev-parse HEAD)")
fi
if [[ "$mode" == pair-e2e ]]; then
  # A tag of this run only for the Mac app built below: its own bundle id, socket, settings and state.
  # A tagged dev Mac's hostd registers in the build space dev:<tag> (CMUX_BUILD_SPACE, #43648), and a
  # phone lists only the Macs of its own space: the plain Demo build (no CMUX_MOBILE_DEV_TAG) is in the
  # default space, lists 0 Macs, refuses the Mac's code ("pairing code for a space this account is not
  # in") and never asks to pair. So the phone gets the Mac's tag as its dev tag: both are in dev:<tag>, as a
  # hand-off's same-tag Mac and iPhone are. It is that tag's app too (`dev.cmux.mobile.<tag>`, as a
  # hand-off's): the tagged Mac's dev auto-approve pairs only its own tag's phone (IPhoneDevAutoApprove),
  # the one way a phone pairs with no person since the QR code went (#48532). The rig installs by the
  # bundle id the build reports (CFBundleIdentifier, below).
  # The Mac app's DerivedData is kept per slot ($dd_root/mac-dd, one at most), keyed on the tree (ios_pair_mac_dd.py):
  # a rerun of the same tree reuses its tag and builds into it (nothing to compile), where it used to build the whole
  # Mac app again (#74771 run 21, the tree of run 20: about 46 min on a fleet mini, 2026-12-06). A checkout with tracked
  # changes over HEAD (an ios-live patch) keeps none. CMUX_IOS_PAIR_KEEP_MAC_DD=0: never kept, as before.
  mac_keep_tree=""
  if [[ "${CMUX_IOS_PAIR_KEEP_MAC_DD:-1}" != 0 ]] && git diff --quiet --ignore-submodules=all HEAD -- 2>/dev/null; then
    mac_keep_tree="$(git rev-parse -q --verify 'HEAD^{tree}' 2>/dev/null || true)"
  fi
  mac_tag="iospair-$(git rev-parse --short=8 HEAD)-$$"
  mac_new_tag="$mac_tag"
  mac_dd_how=fresh
  if ! read -r mac_dd_how mac_tag < <(python3 -I scripts/ci/ios_pair_mac_dd.py pick "$dd_root" "$mac_keep_tree" \
    "$xcode_identity" "$mac_new_tag") || [[ "$mac_tag" != iospair-* ]]; then
    mac_dd_how=fresh
    mac_tag="$mac_new_tag"
  fi
  build_settings+=("CMUX_MOBILE_DEV_TAG=.$mac_tag")
  build_settings+=("CMUX_MOBILE_TAG=.$mac_tag")
fi
# device_app_build: the unsigned Demo device app (handoff) into $dd_root/dd-device, its log in
# $work/build-device.log, with Xcode's compilation cache (2026-11-29, Leo: "speaking of. can we do faster iphone
# builds?"). Every device build compiled every module cold: DerivedData is this step's own $work. The cache is
# content-addressed, so a hit is the output of the same inputs, never a stale incremental state. On a fleet Mac
# scripts/ci/fleet-compilation-cache.sh hands out the managed fleet CAS (the macOS nightly and the INTERNAL archive
# read the same one), with prefix mapping so another checkout root still hits; elsewhere $work/../compilation-cache.
# A build that fails on the fleet cache runs once more on the local one (lib/fleet-cache-fallback.sh).
# CMUX_IOS_DEVICE_COMPILATION_CACHE=0 builds it cold, as before.
device_app_xcodebuild() {
  local settings=() setting
  if [[ "${CMUX_IOS_SIM_INDEX_STORE:-0}" != 1 ]]; then
    settings+=(COMPILER_INDEX_STORE_ENABLE=NO)
  fi
  if [[ "${CMUX_IOS_DEVICE_COMPILATION_CACHE:-1}" != 0 ]]; then
    settings+=(COMPILATION_CACHE_ENABLE_CACHING=YES COMPILATION_CACHE_LIMIT_SIZE=3221225472)
    # DerivedData's own root maps too, so a hit holds across checkouts and DerivedData slots.
    while IFS= read -r setting; do settings+=("$setting"); done < <(
      CMUX_FLEET_CAS_DERIVED_DATA="$dd_root/dd-device" bash scripts/ci/fleet-compilation-cache.sh)
    [[ " ${settings[*]} " == *" COMPILATION_CACHE_CAS_PATH="* ]] ||
      settings+=(COMPILATION_CACHE_CAS_PATH="$root/.build/compilation-cache")
  fi
  xcodebuild -project cmux-next-ios/CmuxMobileApp.xcodeproj -scheme CmuxMobileApp -configuration Demo \
    -destination 'generic/platform=iOS' -derivedDataPath "$dd_root/dd-device" \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY= DEVELOPMENT_TEAM=7WLXT3NR37 \
    ARCHS=arm64 ONLY_ACTIVE_ARCH=YES "${build_settings[@]}" ${settings[@]+"${settings[@]}"} build
}
device_app_build() {
  local log="$work/build-device.log" status last tally started=$SECONDS
  rm -f "$log" "$log.retry"
  ios_sim_seed_source_packages "$dd_root/dd-device"
  ios_sim_dd_prune_embedded "$dd_root/dd-device"
  if [[ "${CMUX_IOS_DEVICE_COMPILATION_CACHE:-1}" == 0 || ! -f scripts/ci/lib/fleet-cache-fallback.sh ||
        ! -f scripts/ci/fleet-compilation-cache.sh ]]; then
    CMUX_IOS_DEVICE_COMPILATION_CACHE=0 device_app_xcodebuild >"$log" 2>&1 && status=0 || status=$?
    note "- device app compilation cache: off; xcodebuild $((SECONDS - started)) s"
    return "$status"
  fi
  # shellcheck disable=SC1091
  source scripts/ci/lib/fleet-cache-fallback.sh
  local where=local
  cmux_fleet_cache_in_use scripts/ci && where="managed fleet CAS"
  cmux_fleet_cache_build scripts/ci "$log" device_app_xcodebuild >/dev/null && status=0 || status=$?
  last="$log"; [[ ! -f "$log.retry" ]] || { last="$log.retry"; where="$where, retried on local"; cp "$log.retry" "$log"; }
  # Xcode's own tally ("N hits / M cacheable tasks"; release-build-summary.sh reads the same line).
  tally=$(grep -oE '[0-9]+ *(hits? *)?/ *[0-9]+ +cacheable tasks?' "$last" | tail -n 1 || true)
  note "- device app compilation cache: $where, ${tally:-no hits line}; xcodebuild $((SECONDS - started)) s"
  return "$status"
}
ios_sim_compilation_cache_settings "$dd"
build_command=(xcodebuild -project cmux-next-ios/CmuxMobileApp.xcodeproj -scheme CmuxMobileApp -configuration "$configuration"
  -destination 'generic/platform=iOS Simulator' -derivedDataPath "$dd"
  CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= ARCHS=arm64 ONLY_ACTIVE_ARCH=YES
  ${build_settings[@]+"${build_settings[@]}"} ${sim_cache_settings[@]+"${sim_cache_settings[@]}"} build)
if [[ "$mode" == release-build ]]; then
  printf '%q ' "${build_command[@]}" >"$out/build-command.txt"
  printf '\n' >>"$out/build-command.txt"
  note "- configuration: Release; destination: generic/platform=iOS Simulator; signing: ${release_sign:-disabled}"
  note "- compilation conditions: Release defaults; no injected DEBUG or CMUX_MOBILE_DEMO"
fi
# The UI tests' own build (test ui=SUITE, $ui_config in dd-ui). Only for plain UI suites (no cold suites,
# duress, net or profile, which build on their own below). The UI section runs test-without-building on it.
# With kit tests too (only=), it starts beside the Demo build, which they need; a failed prebuild leaves
# that section's `test` (it builds and reports the error as before). With no kit tests (run_kit=0) it is the
# step's one build: the launch check takes its app, so a 4-core worker no longer compiles the app twice side
# by side (Demo and $ui_config) for a launch check and the UI tests.
ui_prebuild_pid="" ui_prebuild_t0=0 ui_one_build=0
ui_prebuild_args=()
if [[ "$mode" == test && ${#ui_suites[@]} -gt 0 && ${#ui_cold[@]} -eq 0 && ${#duress_specs[@]} -eq 0 &&
  ${#net_profiles[@]} -eq 0 && $ui_profile -eq 0 ]]; then
  ui_prebuild_args=(-project cmux-next-ios/CmuxMobileApp.xcodeproj -scheme CmuxMobileApp -configuration "$ui_config"
    -destination 'generic/platform=iOS Simulator' -enableCodeCoverage NO -derivedDataPath "$dd_root/dd-ui"
    CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= CMUX_MOBILE_APPLE_SIGN_IN=YES
    ARCHS=arm64 ONLY_ACTIVE_ARCH=YES -quiet)
  [[ "$ui_config" != Demo ]] || ui_prebuild_args+=('SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) DEBUG CMUX_MOBILE_DEMO')
  ios_sim_compilation_cache_settings "$dd_root/dd-ui"
  ui_prebuild_args+=(${sim_cache_settings[@]+"${sim_cache_settings[@]}"})
  [[ $run_kit -eq 1 ]] || ui_one_build=1
  if [[ $ui_one_build -eq 0 ]]; then
    # Resolve the Swift packages once first: both builds share SwiftPM's artifact cache
    # (~/Library/Caches/org.swift.swiftpm), and on a cold cache (a hosted runner) the two raced to
    # download the same binary targets, one failing "already exists in file system" (exit 74), so the
    # UI suite ran no test. Warm, this takes a few seconds; a failure leaves the builds to report it.
    xcodebuild -resolvePackageDependencies -project cmux-next-ios/CmuxMobileApp.xcodeproj -scheme CmuxMobileApp \
      -derivedDataPath "$dd_root/dd-ui" >"$work/spm-resolve.log" 2>&1 ||
      note "- SwiftPM resolve before the parallel builds: failed ($(tail -n 1 "$work/spm-resolve.log"))"
  fi
  ios_sim_dd_guard "$dd_root/dd-ui"
  if [[ $ui_one_build -eq 0 ]]; then
    ui_prebuild_t0=$SECONDS
    ui_build_for_testing "${ui_prebuild_args[@]}" &
    ui_prebuild_pid=$!
  fi
fi
if [[ $ui_one_build -eq 1 ]]; then
  status=0
  ui_build_for_testing "${ui_prebuild_args[@]}" || status=$?
  grep -E "error:|BUILD (SUCCEEDED|FAILED)" "$work/ui-build.log" | sort -u | head -40 || true
  [[ $status -eq 0 ]] || {
    cp "$work/ui-build.log" "$out/ui-build.log" 2>/dev/null || true
    note "- UI test build (build-for-testing, the step's one build): exit $status"
    tail -40 "$work/ui-build.log"; exit 1; }
  ios_sim_built
  ui_prebuild_status=0
  configuration="$ui_config"
  app="$dd_root/dd-ui/Build/Products/$ui_config-iphonesimulator/CmuxMobileApp.app"
  note "- one build: the UI tests' build-for-testing ($ui_config, dd-ui) gives the launch check its app; no Demo build beside it"
else
ios_sim_dd_guard "$dd"
set +e
"${build_command[@]}" >"$work/build.log" 2>&1
status=$?
  if [[ $status -ne 0 ]] && "$root/scripts/cmux-next/stale-pcm-retry-needed.sh" "$work/build.log"; then
    # A kept DerivedData's precompiled modules went stale (headers moved under them): clear and build once more.
    note "- stale precompiled modules in $dd: cleared, built again"
    bash "$root/scripts/cmux-next/clear-stale-scheme-build-state.sh" "$dd"
    "${build_command[@]}" >"$work/build.log" 2>&1
    status=$?
  fi
  if [[ $status -ne 0 && "${CMUX_IOS_SIM_COMPILATION_CACHE:-1}" != 0 && -f "$root/scripts/ci/lib/fleet-cache-fallback.sh" ]]; then
    # shellcheck disable=SC1091
    source "$root/scripts/ci/lib/fleet-cache-fallback.sh"
    if cmux_fleet_cache_in_use "$root/scripts/ci"; then
      note "- simulator build failed on managed fleet compilation cache (exit $status); retrying once on local cache"
      CMUX_CI_FLEET_CACHE_OFF=1 ios_sim_compilation_cache_settings "$dd"
      build_command=(xcodebuild -project cmux-next-ios/CmuxMobileApp.xcodeproj -scheme CmuxMobileApp -configuration "$configuration"
        -destination 'generic/platform=iOS Simulator' -derivedDataPath "$dd"
        CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= ARCHS=arm64 ONLY_ACTIVE_ARCH=YES
        ${build_settings[@]+"${build_settings[@]}"} ${sim_cache_settings[@]+"${sim_cache_settings[@]}"} build)
      if [[ "$mode" == release-build ]]; then
        printf '%q ' "${build_command[@]}" >"$out/build-command.txt"
        printf '\n' >>"$out/build-command.txt"
      fi
      "${build_command[@]}" >"$work/build.log" 2>&1
      status=$?
    fi
  fi
  set -e
  sim_cache_tally="$(grep -oE '[0-9]+ *(hits? *)?/ *[0-9]+ +cacheable tasks?' "$work/build.log" | tail -n 1 || true)"
  [[ -z "$sim_cache_tally" ]] || note "- simulator compilation cache: $sim_cache_tally"
grep -E "error:|BUILD (SUCCEEDED|FAILED)" "$work/build.log" | sort -u | head -40 || true
[[ $status -eq 0 ]] || {
  # The UI build runs in a subshell (ui_build_for_testing &): stop its xcodebuild, then the subshell.
  [[ -z "$ui_prebuild_pid" ]] || { pkill -P "$ui_prebuild_pid" 2>/dev/null; kill "$ui_prebuild_pid" 2>/dev/null; } || true
  tail -40 "$work/build.log"; exit 1; }
ios_sim_built
app="$dd/Build/Products/$configuration-iphonesimulator/CmuxMobileApp.app"
fi
if [[ "$mode" == release-build ]]; then
  [[ -d "$app" ]] || { echo "error: Release app missing at $app" >&2; exit 1; }
  note "- build: $((SECONDS - t0)) s (FFI + xcodegen + Release simulator app)"
  ditto -c -k --zlibCompressionLevel 1 --keepParent "$app" "$out/CmuxMobileApp-Release-simulator.app.zip"
  note "- compile only: no simulator install or launch, TestFlight upload or publication"
  exit 0
fi
bundle_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Info.plist")"
note "- build: $((SECONDS - t0)) s (FFI + xcodegen + $configuration simulator app), bundle $bundle_id"
# Overlap archiving the read-only built .app with launch + kit + UI tests (5-12 s saved on the critical path).
if [[ $kit_only_run -eq 0 && -z "$ui_products_job" && "$ui_slim" != 1 && -d "$app" \
      && "$mode" != screen-proof && ! ( "$mode" == handoff && -n "$handoff_nightly" ) \
      && -z "${CMUX_IOS_CLOUD_PROOF_FILE:-}" && "${CMUX_IOS_OWNER_ACCESS_PROOF:-0}" != 1 ]]; then
  app_zip_path="$out/CmuxMobileApp-$configuration-simulator.app.zip"
  ditto -c -k --zlibCompressionLevel 1 --keepParent "$app" "$app_zip_path" &
  app_zip_pid=$!
fi

# --- handoff: the device app ------------------------------------------------
device_app=""
if [[ "$mode" == handoff && -n "$handoff_nightly" ]]; then
  [[ "$bundle_id" == dev.cmux.mobile.dev ]] ||
    { echo "error: the simulator app is $bundle_id, not dev.cmux.mobile.dev" >&2; exit 1; }
elif [[ "$mode" == handoff ]]; then
  [[ "$bundle_id" == "dev.cmux.mobile.$handoff_tag" ]] ||
    { echo "error: the simulator app is $bundle_id, not dev.cmux.mobile.$handoff_tag" >&2; exit 1; }
  t0=$SECONDS
  # Unsigned: the person's Mac signs it for its phones. DEVELOPMENT_TEAM still names the team, so
  # Info.plist's CmuxMobileKeychainGroup is the group the local signature grants.
  set +e
  device_app_build
  status=$?
  set -e
  grep -E "error:|BUILD (SUCCEEDED|FAILED)" "$work/build-device.log" | sort -u | head -40 || true
  [[ $status -eq 0 ]] || { tail -40 "$work/build-device.log"; exit 1; }
  device_app="$dd_root/dd-device/Build/Products/Demo-iphoneos/CmuxMobileApp.app"
  device_bundle="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$device_app/Info.plist")"
  [[ "$device_bundle" == "$bundle_id" ]] || { echo "error: the device app is $device_bundle, not $bundle_id" >&2; exit 1; }
  note "- device build: $((SECONDS - t0)) s (Demo, unsigned), bundle $device_bundle"
fi

# --- listperf: the base app -------------------------------------------------
base_app=""
# build_base_app: the app at $listperf_base in $base_src, as base_app; exits on a failure.
build_base_app() {
  t0=$SECONDS
  # A fleet step's checkout has no origin: the base comes the way the step's own commit
  # does (glaeda's mirror, the host reference, else GitHub by URL; cmux#31442).
  bash scripts/ci/ios-sim-fetch-commit.sh "$listperf_base" ||
    { echo "error: could not fetch base $listperf_base" >&2; exit 1; }
  base_src="$work/base-src"
  for f in "${listperf_rig[@]:0:1}"; do
    [[ "$mode" != clips ]] || break  # a clip's before needs no rig
    git cat-file -e "$listperf_base:$f" 2>/dev/null ||
      { echo "error: base $listperf_base has no $f (graft the rig onto the base first)" >&2; exit 2; }
  done
  # A step killed before its EXIT trap ran (a cancel's SIGKILL) leaves base-src registered after the next
  # checkout cleared its folder, and every later `worktree add` here fails "is a missing but already
  # registered worktree" (a cloud Mac's step-warm/slot-2, steps 8998954a then ad817338, 2026-12-03). Drop that
  # registration, and anything left at the path, before adding it again.
  if [[ -d "$base_src" ]]; then
    find "$base_src" -mindepth 2 -maxdepth 2 -print0 2>/dev/null | xargs -0 -P 8 -n 8 rm -rf -- 2>/dev/null || true
    rm -rf -- "$base_src" 2>/dev/null || true
  fi
  git worktree prune >/dev/null 2>&1 || true
  GIT_CONFIG_COUNT=4 \
    GIT_CONFIG_KEY_0=checkout.workers GIT_CONFIG_VALUE_0=0 \
    GIT_CONFIG_KEY_1=gc.auto GIT_CONFIG_VALUE_1=0 \
    GIT_CONFIG_KEY_2=maintenance.auto GIT_CONFIG_VALUE_2=false \
    GIT_CONFIG_KEY_3=core.fsync GIT_CONFIG_VALUE_3=none \
    git worktree add --quiet --detach "$base_src" "$listperf_base" || exit 1
  base_ffi="$("${ffi_cache[@]}" key "$base_src" "$work/ffi-inputs-base.json" 2>>"$ffi_log")" || base_ffi=""
  if [[ -n "$ffi_key" && "$base_ffi" == "$ffi_key" ]]; then
    # The same FFI inputs as the head: its build.
    { mkdir -p "$base_src/$(dirname "$ffi_xcf")" "$base_src/$(dirname "$ffi_swift")" &&
      rm -rf "${base_src:?}/$ffi_xcf" &&
      { cp -c -R "$ffi_xcf" "$base_src/$ffi_xcf" 2>/dev/null || { rm -rf "${base_src:?}/$ffi_xcf"; cp -R "$ffi_xcf" "$base_src/$ffi_xcf"; }; } &&
      cp "$ffi_swift" "$base_src/$ffi_swift"; } || exit 1
    base_ffi_how="the head's (same inputs)"
  else
    (cd "$base_src" && JOBS="${JOBS:-8}" bash cmux-next-ios/rust/scripts/build-xcframework.sh) >"$work/ffi-base.log" 2>&1 || {
      tail -60 "$work/ffi-base.log"; echo "error: base CmuxMobileLinkFFI.xcframework build failed" >&2; exit 1; }
    base_ffi_how="built"
  fi
  (cd "$base_src/cmux-next-ios" && "$xcodegen" generate -q) >"$work/xcodegen-base.log" 2>&1 || {
    cat "$work/xcodegen-base.log"; echo "error: base xcodegen failed" >&2; exit 1; }
  ios_sim_seed_source_packages "$dd_root/dd-base"
  ios_sim_dd_prune_embedded "$dd_root/dd-base"
  ios_sim_compilation_cache_settings "$dd_root/dd-base" "$base_src"
  set +e
  xcodebuild -project "$base_src/cmux-next-ios/CmuxMobileApp.xcodeproj" -scheme CmuxMobileApp -configuration Demo \
    -destination 'generic/platform=iOS Simulator' -derivedDataPath "$dd_root/dd-base" \
    CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= ARCHS=arm64 ONLY_ACTIVE_ARCH=YES \
    "${build_settings[@]}" ${sim_cache_settings[@]+"${sim_cache_settings[@]}"} build >"$work/build-base.log" 2>&1
  status=$?
  set -e
  cp "$work/build-base.log" "$out/build-base.log" 2>/dev/null || true
  grep -E "error:|BUILD (SUCCEEDED|FAILED)" "$work/build-base.log" | sort -u | head -40 || true
  [[ $status -eq 0 ]] || { tail -40 "$work/build-base.log"; exit 1; }
  base_app="$dd_root/dd-base/Build/Products/Demo-iphonesimulator/CmuxMobileApp.app"
  base_bundle="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$base_app/Info.plist")" || exit 1
  [[ "$base_bundle" == "$bundle_id" ]] || { echo "error: base bundle $base_bundle is not the head's $bundle_id" >&2; exit 1; }
  note "- base build: $((SECONDS - t0)) s at $listperf_base (FFI: $base_ffi_how)"
}
base_src=""
if [[ ( "$mode" == listperf || "$mode" == energy ) && -n "$listperf_base" ]]; then
  build_base_app
elif [[ "$mode" == clips && -n "$listperf_base" ]]; then
  # A clip's before is its own: a base that does not fetch or build leaves the after to record.
  base_src="$work/base-src"  # set here, so the EXIT trap removes a worktree the subshell made
  if ( build_base_app ) >"$work/base-app.log" 2>&1; then
    base_app="$dd_root/dd-base/Build/Products/Demo-iphonesimulator/CmuxMobileApp.app"
  else
    tail -40 "$work/base-app.log" || true
    note "- before: no app at $listperf_base: $(tail -n 1 "$work/base-app.log")"
  fi
elif [[ -n "$parity_base" ]]; then
  # ux-parity: the shipped app, built as the head's UI-test app is (Demo, the same conditions, Sign in with Apple).
  listperf_base="$parity_base"
  build_settings+=(CMUX_MOBILE_APPLE_SIGN_IN=YES)
  compile_open "ux-parity base app"
  build_base_app
  compile_close
fi

fi  # end kit_only_run app build skip

# --- Simulator --------------------------------------------------------------
# The UI tests' build (started beside the Demo build above) ends before anything is timed on a simulator.
# As the step's one build (ui_one_build) it already ended above with status 0: keep it.
[[ $ui_one_build -eq 1 ]] || ui_prebuild_status=""
if [[ -n "$ui_prebuild_pid" ]]; then
  ui_prebuild_status=0
  wait "$ui_prebuild_pid" || ui_prebuild_status=$?
  note "- UI test build (build-for-testing, beside the Demo build): exit $ui_prebuild_status, $((SECONDS - ui_prebuild_t0)) s from its start"
  if [[ $ui_prebuild_status -ne 0 ]]; then
    tail -40 "$work/ui-build.log"
    cp "$work/ui-build.log" "$out/ui-build.log" 2>/dev/null || true
  fi
fi
compile_close
fi  # end local build; the launch check below is shared with restored products
if [[ $kit_only_run -eq 1 ]]; then
  if [[ "${CMUX_CI_SIM_SLIM:-0}" == 1 && -f "${CMUX_CI_SIM_STATE:-/nonexistent}/fallback" ]]; then
    note "- simulators: stock (slimming fell back: $(head -c 300 "$CMUX_CI_SIM_STATE/fallback"))"
  elif [[ "${CMUX_CI_SIM_SLIM:-0}" == 1 ]]; then
    note "- simulators: slim (features: ${CMUX_CI_SIM_FEATURES:-none})"
  else
    note "- simulators: stock"
  fi
  note "- simulator: ${device_type##*.} on ${runtime##*.}"
  if [[ -n "$sim_device" ]]; then
    note "- device: $device_name ($device_type), from device=$sim_device"
  else
    note "- device: $device_name ($device_type), the default"
  fi
else
if [[ -n "${launch_boot_pid:-}" ]]; then
  launch_boot_rc=0
  wait "$launch_boot_pid" || launch_boot_rc=$?
  launch_boot_pid=""
  [[ ! -s "$work/launch-sim-boot.log" ]] || cat "$work/launch-sim-boot.log" >&2
  if [[ -z "$udid" && -s "$work/launch-sim-udid" ]]; then
    udid="$(cat "$work/launch-sim-udid")"
  fi
  if [[ -z "$udid" ]]; then
    launch_sim_create_once
    sim_boot_and_wait --set "$sims" "$udid"
  elif [[ $launch_boot_rc -ne 0 ]]; then
    sim_boot_and_wait --set "$sims" "$udid"
  fi
else
  sim_boot_and_wait --set "$sims" "$udid"
fi
# Launch simulator has finished booting and released the host boot lock; overlap the UI test
# simulator's create+slim+boot (45-60 s on SIMWARM_MISS) with launch install/settle/screenshot
# when no kit tests run. When kit tests DO run (run_kit=1), defer UI preboot until right after
# test_udid is deleted (before kit keep_test_logs) so kit tests do not race ui_udid for the
# host's warm simulator pool or run alongside 95 idle simulator processes (~1-3 GB RAM).
if [[ $run_kit -eq 0 && $((${#ui_suites[@]} + ${#ui_cold[@]})) -gt 0 && "${CMUX_IOS_SIM_PREBOOT_UI:-1}" != 0 ]]; then
  sim_preboot_ui_start "cmux-next-ios-sim-ui-${CMUX_CI_STEP_KEY:-local}" "$device_type" "$runtime" "$work"
fi
if [[ "${CMUX_CI_SIM_SLIM:-0}" == 1 && -f "${CMUX_CI_SIM_STATE:-/nonexistent}/fallback" ]]; then
  note "- simulators: stock (slimming fell back: $(head -c 300 "$CMUX_CI_SIM_STATE/fallback"))"
elif [[ "${CMUX_CI_SIM_SLIM:-0}" == 1 ]]; then
  note "- simulators: slim (features: ${CMUX_CI_SIM_FEATURES:-none})"
else
  note "- simulators: stock"
fi
simctl ui "$udid" appearance dark >/dev/null 2>&1 || true
note "- simulator: ${device_type##*.} on ${runtime##*.}"
if [[ -n "$sim_device" ]]; then
  note "- device: $device_name ($device_type), from device=$sim_device"
else
  note "- device: $device_name ($device_type), the default"
fi
if [[ $reduce_motion -eq 1 ]]; then
  rm_value="$(sim_reduce_motion "$udid" "$sims")" || {
    note "- reduce motion: FAIL: com.apple.Accessibility ReduceMotionEnabled read back in the simulator: '$rm_value'"; exit 3; }
  note "- reduce motion: on, com.apple.Accessibility ReduceMotionEnabled read back in the simulator: $rm_value"
fi
simctl install "$udid" "$app"
simctl launch "$udid" "$bundle_id" >/dev/null
# Until the first screen has drawn and holds still: three screenshots in a row the same, 0.5 s apart, at most 30 s.
# Best effort: past it, the capture below shows whatever is on screen.
settle_png="$out/screens/.launch-settle.png" settle_last="" settle_same=0
for _ in $(seq 60); do
  settle_hash="$(simctl io "$udid" screenshot "$settle_png" >/dev/null 2>&1 && shasum -a 256 "$settle_png" | awk '{ print $1 }')" || settle_hash=""
  if [ -n "$settle_hash" ] && [ "$settle_hash" = "$settle_last" ]; then settle_same=$((settle_same + 1)); else settle_same=0; fi
  [ "$settle_same" -ge 2 ] && break
  settle_last="$settle_hash"
  sleep 0.5
done
if [ "$settle_same" -ge 2 ] && [ -s "$settle_png" ]; then
  mv -f "$settle_png" "$out/screens/launch.png"
else
  rm -f "$settle_png"
  note "- launch: the screen never held still in 30 s; captured as it is"
  simctl io "$udid" screenshot "$out/screens/launch.png" >/dev/null
fi
simctl terminate "$udid" "$bundle_id" >/dev/null 2>&1 || true
note "- launch: ok, screens/launch.png"
# What the app itself read: its DEBUG launch line (CmuxMobileApp.init), from the simulator's log.
# With reducemotion=1 the app must have seen it: false or no line fails the step (exit 3).
a11y_log="$(simctl spawn "$udid" log show --last 5m --style compact \
  --predicate 'subsystem == "dev.cmux.mobile" AND category == "accessibility"' 2>/dev/null || true)"
a11y_ok=1
a11y_seen="$(reduce_motion_app_verdict "$a11y_log")" || a11y_ok=0
note "- app at launch: UIAccessibility.isReduceMotionEnabled: $a11y_seen"
if [[ $reduce_motion -eq 1 && $a11y_ok -eq 0 ]]; then
  note "- reduce motion: FAIL: the app did not see Reduce Motion at launch (isReduceMotionEnabled: $a11y_seen)"
  exit 3
fi
[[ $reduce_motion -eq 0 ]] || note "- reduce motion: PASS: the app saw isReduceMotionEnabled=true at launch"
# The simulator's memory at launch (simslim measure: phys_footprint of its processes, slim or stock),
# for the fleet's stock-versus-slim comparison. Read-only; never fails the step.
if [[ -n "${CMUX_CI_SIMSLIM:-}" && -x "${CMUX_CI_SIMSLIM}" ]] &&
  "${CMUX_CI_SIMSLIM}" --set "$sims" measure "$udid" --json >"$out/simulator-memory.json" 2>/dev/null; then
  note "- simulator memory at launch: $(tr -d '\n' <"$out/simulator-memory.json" | head -c 300)"
else
  rm -f "$out/simulator-memory.json"
fi
# In test mode, $udid is never used again after the launch check except for app-log.txt.
# Capture app-log.txt now (before a long UI test run ages the logs past --last 10m) and
# shut $udid down so ~95 processes / ~800 MB RAM are freed before kit and UI tests run.
if [[ "$mode" == test && -z "${CMUX_IOS_CLOUD_PROOF_FILE:-}" && "${CMUX_IOS_OWNER_ACCESS_PROOF:-0}" != 1 ]]; then
  simctl spawn "$udid" log show --last 10m --style compact --predicate 'process == "CmuxMobileApp"' 2>/dev/null |
    python3 -I scripts/ci/cmux_next_pair_e2e.py --redact > "$out/app-log.txt" || true
  app_log_captured=1
  simctl shutdown "$udid" >/dev/null 2>&1 || true
fi
fi


# --- handoff: the simulator check, signed in ---------------------------------
# The agent account the worker keeps for simulator sign-in (hq build-fleet README, "Sign-in"):
# KEY=VALUE lines, read here without sourcing the file and never printed. The app proves each
# launch with its DEBUG readiness receipt (cmux-next-ios/scripts/handoff_receipt.py checks it):
# first signed in from the injected account (auto_login), then relaunched with no credentials
# and signed in from its own Keychain (restored). A check that fails is recorded, not fatal.
handoff_sim_status="" handoff_sim_reason=""
if [[ "$mode" == handoff && -n "$handoff_nightly" ]]; then
  t0=$SECONDS
  set +e
  python3 -I scripts/ci/cmux_next_nightly_attach.py --udid "$udid" --sims "$sims" --bundle-id "$bundle_id" \
    --ios-app "$app" --out "$out" --build "$handoff_nightly" 2>&1 | tee "$work/nightly-attach.log"
  status=${PIPESTATUS[0]}
  set -e
  grep '^NIA ' "$work/nightly-attach.log" | sed 's/^NIA /- nightly attach: /' >>"$summary" || true
  note "- nightly attach: exit $status in $((SECONDS - t0)) s (nightly-attach.mp4, nightly-attach/, nightly-attach.json)"
  (cd "$out" && rm -f evidence.zip && zip -qr -1 -n .png:.mp4:.jpg:.jpeg:.zip:.gz evidence.zip . -x evidence.zip)
  cat "$summary"
  exit "$status"
fi
if [[ "$mode" == handoff ]]; then
  t0=$SECONDS
  handoff_check() {
    # The step's own sign-in session, sealed from the submitter's Mac (cmux-ci run --sign-in agent,
    # hq build-fleet `sign_in`): no worker account file, no password. Only the auto_login launch
    # gets its refresh token, and it is dropped from this shell after the legs.
    local receipt client nonce data rec_pid=""
    # shellcheck source=scripts/lib/fleet-signin-session.sh
    source scripts/lib/fleet-signin-session.sh
    cmux_fleet_signin_load || { handoff_sim_reason="$CMUX_FLEET_SIGNIN_ERROR"; return 1; }
    local account
    account="$CMUX_FLEET_SIGNIN_EMAIL"
    client="$(python3 -I -c 'import uuid,sys; print(uuid.uuid5(uuid.NAMESPACE_URL, "cmux-ios-dogfood-client:%s:%s" % (sys.argv[1], sys.argv[2])))' "$bundle_id" "$udid")"
    receipt="$work/readiness.json"
    # xcrun itself in the background, never the simctl() wrapper: `wrapper &` is a subshell, which
    # ignores SIGINT (an async command in a non-interactive shell) and waits on its xcrun, so the
    # SIGINT below never reached the recorder and the step hung until its 6 h timeout (2026-11-18).
    # The primary display's flag (sim_display, a two-display phone) is read first, in the foreground.
    local rec_display rec_out="$out/recording.mp4"
    rec_stage_dir=""
    if declare -F sim_path_on_boot_volume >/dev/null 2>&1 && ! sim_path_on_boot_volume "$out"; then
      local rec_io_root
      rec_io_root="$(sim_io_root)"
      mkdir -p "$rec_io_root"
      rec_stage_dir="$(mktemp -d "${rec_io_root%/}/cmux-sim-rec.XXXXXX")"
      rec_out="$rec_stage_dir/recording.mp4"
    fi
    rec_display="$(sim_display "$udid" "$sims")"
    xcrun simctl --set "$sims" io "$udid" recordVideo ${rec_display:+"$rec_display"} --codec h264 --force "$rec_out" >"$work/recording.log" 2>&1 &
    rec_pid=$!
    # Until the recorder says "Recording started" (simctl prints it once its first frame is in), at most 10 s.
    for _ in $(seq 100); do
      grep -q "Recording started" "$work/recording.log" 2>/dev/null && break
      kill -0 "$rec_pid" 2>/dev/null || break
      sleep 0.1
    done
    grep -q "Recording started" "$work/recording.log" 2>/dev/null ||
      note "- recording: the recorder never said it started in 10 s ($(tail -n 1 "$work/recording.log" 2>/dev/null))"
    for leg in auto_login restored; do
      nonce="$(python3 -I -c 'import secrets; print(secrets.token_hex(16))')"
      simctl terminate "$udid" "$bundle_id" >/dev/null 2>&1 || true
      if [[ "$leg" == auto_login ]]; then
        SIMCTL_CHILD_CMUX_DOGFOOD_READINESS_NONCE="$nonce" SIMCTL_CHILD_CMUX_DOGFOOD_CLIENT_ID="$client" \
          cmux_fleet_signin_simctl --set "$sims" launch "$udid" "$bundle_id" >/dev/null ||
          { handoff_sim_reason="simctl launch failed ($leg)"; break; }
      else
        SIMCTL_CHILD_CMUX_DOGFOOD_READINESS_NONCE="$nonce" SIMCTL_CHILD_CMUX_DOGFOOD_CLIENT_ID="$client" \
          xcrun simctl --set "$sims" launch "$udid" "$bundle_id" >/dev/null ||
          { handoff_sim_reason="simctl launch failed ($leg)"; break; }
      fi
      data="$(simctl get_app_container "$udid" "$bundle_id" data)"
      local deadline=$((SECONDS + 120)) verdict="" rc=1
      while (( SECONDS < deadline )); do
        rm -f "$receipt"
        cp "$data/Library/Application Support/cmux-dogfood/readiness.json" "$receipt" 2>/dev/null || { sleep 2; continue; }
        rc=0
        verdict="$(python3 -I cmux-next-ios/scripts/handoff_receipt.py check "$receipt" --nonce "$nonce" \
          --client-id "$client" --bundle-id "$bundle_id" --account "$account" --session "$leg" \
          --git-sha "$(git rev-parse HEAD)" --dev-tag "$handoff_tag" 2>&1)" || rc=$?
        [[ $rc -eq 1 ]] || break
        sleep 2
      done
      sleep 3  # the signed-in screen settles after the receipt (bounded; for the screenshot only)
      simctl io "$udid" screenshot "$out/screens/signed-in-$leg.png" >/dev/null 2>&1 || true
      cp "$receipt" "$out/readiness-$leg.json" 2>/dev/null || true
      if [[ $rc -ne 0 ]]; then
        handoff_sim_reason="$leg: ${verdict:-no readiness receipt in 120 s}"
        break
      fi
      note "- simulator $leg: $verdict (screens/signed-in-$leg.png)"
    done
    cmux_fleet_signin_forget
    # recordVideo finishes the file on SIGINT; one that has not stopped in 30 s is ended (bounded).
    if [[ -n "$rec_pid" ]]; then kill -INT "$rec_pid" 2>/dev/null || true; for _ in $(seq 1 30); do kill -0 "$rec_pid" 2>/dev/null || break; sleep 1; done; ! kill -0 "$rec_pid" 2>/dev/null || kill -TERM "$rec_pid" 2>/dev/null || true; wait "$rec_pid" 2>/dev/null || true; fi
    if [[ -n "${rec_stage_dir:-}" ]]; then
      [[ ! -f "$rec_out" ]] || mv -f "$rec_out" "$out/recording.mp4" || true
      rm -rf "$rec_stage_dir"
      rec_stage_dir=""
    fi
    simctl terminate "$udid" "$bundle_id" >/dev/null 2>&1 || true
    [[ -z "$handoff_sim_reason" ]]
  }
  if handoff_check; then
    handoff_sim_status=pass
  else
    handoff_sim_status=fail
    note "- simulator check: FAIL: $handoff_sim_reason"
  fi
  note "- simulator check: $((SECONDS - t0)) s, $handoff_sim_status"
fi

# keep_test_logs LOG XCRESULT NAME: the run's log, console output (print
# lines), per-test results, counts and failures into the artifact as NAME-*.
keep_test_logs() {
  local log=$1 bundle=$2 name=$3
  cp "$log" "$out/$name-test.log" 2>/dev/null || true
  mkdir -p "$out/$name-attachments"
  # All four xcresulttool queries read the immutable .xcresult bundle and write disjoint files;
  # run them concurrently so kit/ui result export does not serialize four xcresulttool passes.
  local p_log p_tests p_att p_sum
  (xcrun xcresulttool get log --type console --path "$bundle" > "$out/$name-console.txt" 2> "$out/$name-console-error.txt" || true) &
  p_log=$!
  (xcrun xcresulttool get test-results tests --path "$bundle" --compact > "$out/$name-tests.json" 2>/dev/null || true) &
  p_tests=$!
  (xcrun xcresulttool export attachments --path "$bundle" --output-path "$out/$name-attachments" > "$out/$name-attachments-export.log" 2>&1 || true) &
  p_att=$!
  (
    xcrun xcresulttool get test-results summary --path "$bundle" --compact 2>/dev/null | python3 -c '
import json, sys
d = json.load(sys.stdin)
print("passed %s, failed %s, skipped %s" % (d.get("passedTests"), d.get("failedTests"), d.get("skippedTests")))
' > "$out/$name-tests-counts.txt" 2>/dev/null || rm -f "$out/$name-tests-counts.txt"
  ) &
  p_sum=$!
  wait "$p_log" || true
  # A bench test's own result lines go in the step log: a failed step uploads no
  # artifact, and a run that missed its bound in one cell (heavy duress) is the
  # number most worth reading (2026-11-26: an idle+heavy attach run on cmux9
  # failed under heavy and left nothing readable for 4 h of queue and build).
  grep -hoE 'attach first frame( median \(warm\))?: .*' "$log" "$out/$name-console.txt" 2>/dev/null |
    awk '!seen[$0]++' | head -80 | sed "s/^/- $name: /" | tee -a "$summary" || true
  wait "$p_tests" || true
  python3 -c '
import json, sys
def walk(node, path):
    if node.get("nodeType") == "Test Case" and node.get("result") == "Failed":
        print("FAILED:", " / ".join(path))
        for child in node.get("children", []):
            if child.get("nodeType") == "Failure Message":
                print("   ", child.get("name"))
    for child in node.get("children", []):
        walk(child, path + [child.get("name", "")])
for root in json.load(open(sys.argv[1])).get("testNodes", []):
    walk(root, [root.get("name", "")])
' "$out/$name-tests.json" > "$out/$name-tests-failures.txt" 2>/dev/null || true
  wait "$p_att" || true
  wait "$p_sum" || true
}

# --- Tests ------------------------------------------------------------------
if [[ ( "$mode" == test || "$mode" == all ) && $run_kit -eq 1 ]]; then
  t0=$SECONDS
  kit_prism_state=""
  kit_prism_filter=""
  kit_prism_hit=0
  if [[ "$mode" == test && $reduce_motion -eq 0 && "${CMUX_IOS_SIM_KIT_PRISM_CACHE:-1}" != 0 \
        && -z "${CMUX_IOS_CLOUD_PROOF_FILE:-}" && "${CMUX_IOS_OWNER_ACCESS_PROOF:-0}" != 1 \
        && -n "${ffi_key:-}" && -f "$root/scripts/ci/reuse_package_results.py" ]]; then
    # Fail-open cross-commit prismd L1 AC check for CmuxMobileKit iOS simulator tests BEFORE
    # creating test_udid (45-60s), building dd-test (184-307s), and running tests (40-621s).
    kit_prism_filter="$(python3 - "$ffi_key" "$device_type" "$runtime" "${CMUX_CI_SIM_SLIM:-0}" "${CMUX_CI_SIM_FEATURES:-none}" "${kit_only[*]-}" <<'PY' 2>/dev/null || true
import hashlib, json, sys
sig = hashlib.sha256(json.dumps(sys.argv[1:], separators=(",", ":")).encode("utf-8")).hexdigest()[:24]
print(f"ios-sim-kit:{sig}")
PY
)"
    if [[ -n "$kit_prism_filter" ]]; then
      kit_prism_state="$(mktemp -t ios-sim-kit-prism-state.XXXXXX)"
      kit_prism_hits="$(mktemp -t ios-sim-kit-prism-hits.XXXXXX)"
      python3 -I "$root/scripts/ci/reuse_package_results.py" \
        --repo "$root" --package cmux-next-ios/CmuxMobileKit \
        --state "$kit_prism_state" --hits-out "$kit_prism_hits" \
        --filter "$kit_prism_filter" \
        --overlay-scope ios-sim \
        --suite-config debug --suite-check >/dev/null 2>&1 || true
      if [[ -s "$kit_prism_hits" ]] && grep -qxF "$kit_prism_filter" "$kit_prism_hits"; then
        kit_prism_hit=1
      fi
      rm -f "$kit_prism_hits"
    fi
  fi
  if [[ "$kit_prism_hit" -eq 1 ]]; then
    test_status=0
    printf 'CmuxMobileKit tests reused from prismd L1 AC (%s)\n' "$kit_prism_filter" >"$out/kit-test.log"
    printf 'reused from prismd L1 AC\n' >"$out/kit-tests-counts.txt"
    [[ ${#kit_only[@]} -eq 0 ]] || note "- kit filter: ${kit_only[*]}"
    note "- CmuxMobileKit tests (iOS simulator): exit 0, reused from prismd L1 AC ($kit_prism_filter), $((SECONDS - t0)) s"
    rm -f "$kit_prism_state"
    if [[ -z "${ui_boot_pid:-}" && -z "${ui_udid:-}" && $((${#ui_suites[@]} + ${#ui_cold[@]})) -gt 0 && "${CMUX_IOS_SIM_PREBOOT_UI:-1}" != 0 ]]; then
      sim_preboot_ui_start "cmux-next-ios-sim-ui-${CMUX_CI_STEP_KEY:-local}" "$device_type" "$runtime" "$work"
    fi
  else
  # xcodebuild sees only the default device set: the tests get their own new
  # iPhone there, deleted by its UDID afterwards (never another step's device).
  # CMUX_CI_SIM_WARM_OK=1: xcodebuild test-without-building runs directly on an already-booted
  # simulator, so leasing a pre-booted warm simulator skips cold creation and boot latency.
  test_udid="$(CMUX_CI_SIM_WARM_OK=1 sim_create "cmux-next-ios-sim-test-${CMUX_CI_STEP_KEY:-local}" "$device_type" "$runtime")"
  [[ $reduce_motion -eq 0 ]] || sim_boot_reduce_motion "$test_udid" "kit test"
  # Swift Testing starts every test at once in one runner; on a shared Mac the wall-clock tests (time limits,
  # deadlines) then starve and fail a different set each run. The width is the cores, as package-test-lane.sh caps
  # it; TEST_RUNNER_ carries it to the simulator's test process (set just before the test run below).
  # Guard: tests/test_ci_kit_test_width.py.
  # Xcode's build/test split (Leo, 2026-11-29, ask-8897af0345: "the xcode build to test test without building
  # whatever"): build-for-testing once, then test-without-building runs its .xctestrun, so the build and the tests
  # each get their own time in the summary and a test-only rerun on this DerivedData builds nothing.
  # Guard: tests/test_ios_sim_kit_build_test_split.py.
  # A stale precompiled module in the kept dd-test is cleared and the build runs ONE more time, as dd and dd-ui are
  # built again: the FFI header this step rebuilt changed under dd-test's modules ("CmuxMobileLinkFFIFFI.h has been
  # modified since the module file ... (size changed from expected 307661 to 307670)", step 7e3195c5 on a cloud Mac's
  # slot-3; 306641 to 307670 in step 5c6e1116 on a fleet mini's slot-1; 2026-11-30) and the suite died at compile time with
  # no test run. No test runs inside this loop (test-without-building runs after it), so a stale-module line in its
  # log is the build's own. A clear the helper refuses leaves no clean retry, and the second build is the last,
  # whatever it says. Any other failure is the verdict. Tested by tests/test_ios_sim_warm_dd.py (ci-guards.yml).
  ios_sim_seed_source_packages "$dd_root/dd-test"
  ios_sim_compilation_cache_settings "$dd_root/dd-test"
  ios_sim_keep_source_paths
  kit_xcb=(-scheme CmuxMobileKit-Package -destination "id=$test_udid,arch=arm64" -enableCodeCoverage NO
    -derivedDataPath "$dd_root/dd-test" CODE_SIGNING_ALLOWED=NO -quiet
    ${sim_cache_settings[@]+"${sim_cache_settings[@]}"})
  # The products and iPhone without the filter: the measured pass below adds its own -only-testing ids.
  kit_xcb_products=("${kit_xcb[@]}")
  kit_xcb+=(${kit_only[@]+"${kit_only[@]}"})
  kit_build_t0=$SECONDS
  compile_open "CmuxMobileKit tests, build-for-testing"
  for kit_try in 1 2; do
    test_status=0
    (cd cmux-next-ios/CmuxMobileKit && xcodebuild build-for-testing "${kit_xcb[@]}") >"$work/test.log" 2>&1 || test_status=$?
    if [[ $test_status -eq 0 || $kit_try -eq 2 ]] || ! "$root/scripts/cmux-next/stale-pcm-retry-needed.sh" "$work/test.log"; then
      break
    fi
    if ! bash "$root/scripts/cmux-next/clear-stale-scheme-build-state.sh" "$dd_root/dd-test"; then
      note "- stale precompiled modules in $dd_root/dd-test: the clear was refused; no clean retry"
      break
    fi
    note "- stale precompiled modules in $dd_root/dd-test: cleared, built again"
  done
  compile_close
  # A last build still stopped by stale modules (stale again after the clear, or the clear refused) has no verdict:
  # any error in it may be the stale state's. In step 5c6e1116 the stale header also failed the FFI bindings that
  # import it ("CmuxMobileLinkFFI.swift:29738:9: error: cannot find 'uniffi_..._checksum_func_harness_tuck' in
  # scope"), and the same step's dd built once cleared. So no test ran, and a run on a cleared dd-test gives the
  # verdict. The note quotes the line the helper matched and goes to the step log, where the controller's
  # stale_modules signature (hq build-fleet/cmd/controller/fleet_alerts.go) reads it: the step is a host fault, not a
  # red test result that stops the ref's other simulator steps. The tail printed below may not carry the line: in
  # step 7e3195c5 it sat about 100 lines above the log's end.
  if [[ $test_status -ne 0 ]] && kit_stale_line="$("$root/scripts/cmux-next/stale-pcm-retry-needed.sh" --print "$work/test.log")"; then
    note "- kit tests did not run (stale precompiled modules in $dd_root/dd-test): $kit_stale_line"
  fi
  kit_build_s=$((SECONDS - kit_build_t0))
  kit_test_s=0
  if [[ $test_status -eq 0 ]]; then
    [[ ${kit_only_run:-0} -eq 0 ]] || ios_sim_built
    kit_test_t0=$SECONDS
    kit_env+=("TEST_RUNNER_SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH=${SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH:-$(sysctl -n hw.physicalcpu 2>/dev/null || echo 4)}")
    rm -rf "$work/kit.xcresult"
    (cd cmux-next-ios/CmuxMobileKit && env ${kit_env[@]+"${kit_env[@]}"} xcodebuild test-without-building "${kit_xcb[@]}" \
      -resultBundlePath "$work/kit.xcresult") >>"$work/test.log" 2>&1 || test_status=$?
    kit_test_s=$((SECONDS - kit_test_t0))
    # The tests that read the main thread's CPU time (CMUX_KIT_MEASURED_ALONE) run after the rest, alone, when the
    # filter selects them: beside the other @MainActor suites their frames measured those suites' work too (T43).
    # Same products and iPhone, no build; their own result bundle (kit-measured-*), lines in SUMMARY.md.
    kit_measured_status=0
    : > "$work/kit-measured.txt"
    (cd cmux-next-ios/CmuxMobileKit && python3 -I ../../scripts/ci/ios_kit_measured_alone.py run \
      --result "$work/kit-measured.xcresult" --summary "$work/kit-measured.txt" ${kit_only[@]+"${kit_only[@]}"} -- \
      xcodebuild test-without-building "${kit_xcb_products[@]}") >"$work/test-measured.log" 2>&1 || kit_measured_status=$?
    while IFS= read -r line || [[ -n "$line" ]]; do note "$line"; done < "$work/kit-measured.txt"
    [[ $test_status -ne 0 ]] || test_status=$kit_measured_status
  else
    tail -60 "$work/test.log"
  fi
  note "- CmuxMobileKit tests: build-for-testing ${kit_build_s} s, test-without-building ${kit_test_s} s"
  xcrun simctl shutdown "$test_udid" >/dev/null 2>&1 || true
  xcrun simctl delete "$test_udid" >/dev/null 2>&1 || true
  test_udid=""
  # Now that the kit simulator is deleted, overlap UI simulator preboot with kit xcresult export.
  if [[ -z "${ui_boot_pid:-}" && -z "${ui_udid:-}" && $((${#ui_suites[@]} + ${#ui_cold[@]})) -gt 0 && "${CMUX_IOS_SIM_PREBOOT_UI:-1}" != 0 ]]; then
    sim_preboot_ui_start "cmux-next-ios-sim-ui-${CMUX_CI_STEP_KEY:-local}" "$device_type" "$runtime" "$work"
  fi
  keep_test_logs "$work/test.log" "$work/kit.xcresult" kit
  [[ ! -d "$work/kit-measured.xcresult" ]] || keep_test_logs "$work/test-measured.log" "$work/kit-measured.xcresult" kit-measured
  counts="$(cat "$out/kit-tests-counts.txt" 2>/dev/null || echo "no result bundle")"
  if [[ -f "$out/kit-tests-failures.txt" ]]; then
    cp "$out/kit-tests-failures.txt" "$out/test-failures.txt" 2>/dev/null || true
    cat "$out/test-failures.txt"
  else
    : > "$out/test-failures.txt"
  fi
  # -only-testing that names no test (a suite in another target, a typo) runs nothing and exits 0:
  # a filtered run that selected no test fails, naming the filter (ios_sim_test_filter.py). A measured test runs in
  # its own pass (skipped in the main one), so that pass's tree counts too.
  kit_trees=("$out/kit-tests.json")
  [[ ! -f "$out/kit-measured-tests.json" ]] || kit_trees+=(--also "$out/kit-measured-tests.json")
  if [[ ${#kit_only[@]} -gt 0 ]] && ! python3 -I scripts/ci/ios_sim_test_filter.py "${kit_trees[@]}" "${kit_only[@]}" | tee "$out/kit-filter.txt"; then
    note "- kit filter selected no test: $(grep '^test filter: FAIL' "$out/kit-filter.txt" | tr '\n' ' ')"
    [[ $test_status -ne 0 ]] || test_status=1
  fi
  # An item whose tests skipped themselves (XCTSkip, by design) is said as a skip, never as a filter miss.
  sed -n 's/^test filter: skipped: /- kit filter: skipped, not missing: /p' "$out/kit-filter.txt" 2>/dev/null | tee -a "$summary" || true
  [[ ${#kit_only[@]} -eq 0 ]] || note "- kit filter: ${kit_only[*]}"
  note "- CmuxMobileKit tests (iOS simulator): exit $test_status, $counts, $((SECONDS - t0)) s"
  if [[ "$test_status" -eq 0 && -n "$kit_prism_state" && -s "$kit_prism_state" && -n "$kit_prism_filter" && -f "$root/scripts/ci/reuse_package_results.py" ]]; then
    python3 -I "$root/scripts/ci/reuse_package_results.py" \
      --repo "$root" --state "$kit_prism_state" --suite-record "$kit_prism_filter" >/dev/null 2>&1 || true
  fi
  [[ -z "$kit_prism_state" ]] || rm -f "$kit_prism_state"
  fi
fi

# --- UI test profile (test ui=... profile) ----------------------------------
# Time Profiler attached to the app the UI tests launch. A watcher waits for the
# app's process in this iPhone's container (never the test runner's) and then
# becomes `xctrace record --attach PID`. Only that process is sampled, so the
# trace stays small and saves in seconds: recording every host process for a
# 100 s test wrote 1.4 GB of samples, and xctrace had not saved them 800 s after
# SIGINT (job b9de5b4d, 2026-12-15), so the trace could not be exported.
profiler="" profile_waiter="" profile_trace="" profile_status=0 profile_t0=0

# stop_profiler PID SECONDS: SIGINT makes xctrace save the trace; after
# SECONDS, TERM, then KILL. A step is never held by a stuck xctrace, also not
# in cleanup. An xctrace that already ended (its app exited) is only reaped.
stop_profiler() {
  local pid=$1 limit=${2:-900} i
  kill -INT "$pid" 2>/dev/null || { wait "$pid" 2>/dev/null || true; return 0; }
  for ((i = 0; i < limit; i++)); do
    kill -0 "$pid" 2>/dev/null || break
    sleep 1
  done
  if kill -0 "$pid" 2>/dev/null; then
    ( trap '' PIPE; echo "cmux-next-ios-sim.sh: xctrace did not save within $limit s of SIGINT; stopping it" >&2 ) || true
    kill -TERM "$pid" 2>/dev/null || true
    for ((i = 0; i < 30; i++)); do
      kill -0 "$pid" 2>/dev/null || break
      sleep 1
    done
    kill -KILL "$pid" 2>/dev/null || true
  fi
  wait "$pid" 2>/dev/null || true
}

# profile_fail MESSAGE: one loud line in SUMMARY.md, and the step fails.
profile_fail() {
  note "- UI test profile: FAILED, $1"
  profile_status=1
}

# ui_profile_start: the watcher, in the background ($profiler). It polls for
# the app every 0.1 s, then execs xctrace on it, so $profiler is xctrace's pid
# from then on; ui_profile_finish stops whichever it is.
ui_profile_start() {
  profile_trace="$work/ui-profile.trace"
  rm -rf "$profile_trace"
  local gate
  if ! gate=$(bash scripts/ci/xctrace-kernel-ok.sh 2>&1); then
    profile_fail "not recorded on this host: $gate"
    return 0
  fi
  local log="$work/ui-profile.log"
  # The app's executable under this iPhone's data folder, with or without launch arguments.
  local pattern="/${ui_udid}/.*/CmuxMobileApp[.]app/CmuxMobileApp( |\$)"
  : >"$log"
  profile_t0=$SECONDS
  (
    t0=$SECONDS
    while :; do
      app_pid="$(pgrep -n -f "$pattern" 2>/dev/null || true)"
      [[ -z "${app_pid}" ]] || break
      sleep 0.1
    done
    echo "cmux-next-ios-sim.sh: app pid ${app_pid} appeared $((SECONDS - t0)) s after the profile started; attaching" >>"$log"
    exec xcrun xctrace record --instrument 'Time Profiler' --attach "${app_pid}" --no-prompt \
      --output "$profile_trace" >>"$log" 2>&1
  ) &
  profiler=$!
  note "- UI test profile: waiting for the app's launch (Time Profiler, attached to the app)"
}

# ui_profile_finish: stop the recording (SIGINT saves the trace), check it has
# time-profile samples, summarize them into the artifact and keep the trace.
ui_profile_finish() {
  [[ -n "$profiler" ]] || return 0
  local t0=$SECONDS table="$work/ui-time-profile.xml" bytes=0 rows limit
  # Saving scales with what was recorded: 8 s per recorded second, 5 to 60 minutes.
  limit=$(( (SECONDS - profile_t0) * 8 ))
  (( limit >= 300 )) || limit=300
  (( limit <= 3600 )) || limit=3600
  if grep -q 'Ctrl-C to stop the recording' "$work/ui-profile.log" 2>/dev/null; then
    stop_profiler "$profiler" "$limit"
  else
    # Still the watcher (the app never launched) or an xctrace that never started recording.
    kill -TERM "$profiler" 2>/dev/null || true
    wait "$profiler" 2>/dev/null || true
    profiler=""
    cp "$work/ui-profile.log" "$out/ui-profile.log" 2>/dev/null || true
    if grep -q 'attaching' "$work/ui-profile.log" 2>/dev/null; then
      profile_fail "xctrace did not start recording the app (ui-profile.log)"
    else
      profile_fail "the app never launched, nothing was recorded (ui-profile.log)"
    fi
    return 0
  fi
  profiler=""
  # Without the dylib-overlap warnings xctrace prints for every simulator runtime library.
  grep -v -e 'dylibs overlap' -e '^ *0x[0-9a-f]*-0x' "$work/ui-profile.log" > "$out/ui-profile.log" 2>/dev/null || true
  note "- UI test profile: saved in $((SECONDS - t0)) s"
  if [[ ! -d "$profile_trace" ]]; then
    profile_fail "xctrace saved no trace (ui-profile.log)"
    return 0
  fi
  xcrun xctrace export --input "$profile_trace" --toc --output "$out/ui-profile-toc.xml" >"$work/ui-profile-export.log" 2>&1 ||
    echo "toc export exit $?" >>"$work/ui-profile-export.log"
  if ! grep -q 'schema="time-profile"' "$out/ui-profile-toc.xml" 2>/dev/null; then
    cat "$work/ui-profile-export.log" >>"$out/ui-profile.log" 2>/dev/null || true
    profile_fail "the trace has no time-profile table (ui-profile-toc.xml, ui-profile.log)"
  elif ! xcrun xctrace export --input "$profile_trace" \
      --xpath '/trace-toc/run[@number="1"]/data/table[@schema="time-profile"]' --output "$table" >>"$work/ui-profile-export.log" 2>&1; then
    cat "$work/ui-profile-export.log" >>"$out/ui-profile.log" 2>/dev/null || true
    profile_fail "exporting the time-profile table failed (ui-profile.log)"
  elif ! python3 -I scripts/ci/ios_sim_time_profile.py "$table" \
      --markdown "$out/ui-profile-summary.md" --json "$out/ui-profile-summary.json" > "$work/ui-profile-brief.txt"; then
    profile_fail "the time-profile table has no samples (ui-profile-summary.json)"
  else
    rows=$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["rows"])' "$out/ui-profile-summary.json" 2>/dev/null || echo "?")
    note "- UI test profile: $rows samples, ui-profile-summary.md"
    # The processes with the most main-thread time, one line each.
    while IFS= read -r line; do note "  - $line"; done < "$work/ui-profile-brief.txt"
  fi
  rm -f "$table"
  ditto -c -k --zlibCompressionLevel 1 --keepParent "$profile_trace" "$out/ui-profile.trace.zip" || true
  if [[ -f "$out/ui-profile.trace.zip" ]]; then bytes=$(wc -c < "$out/ui-profile.trace.zip"); fi
  if (( bytes > 2147483648 )); then
    rm -f "$out/ui-profile.trace.zip"
    note "- UI test profile: the zipped trace was $((bytes >> 20)) MiB, over 2 GiB; dropped (the summary stays)"
  elif (( bytes > 0 )); then
    note "- UI test profile trace: ui-profile.trace.zip ($((bytes >> 20)) MiB)"
  fi
  rm -rf "$profile_trace"
}

# Cold suites (ui=*ColdUITests, ui=*ColdLiveUITests): each test*Cold method of the suite, once per fresh boot of the
# UI tests' iPhone (shut down, booted, then the one test), CMUX_LAUNCH_COLD_RUNS times (default 10,
# at most 30). The app's LAUNCHTTI lines from every run go to launch-tti.jsonl; each run's console
# and per-test results to ui-cold/.
ui_cold_tests() {
  local matrix_slug="${1:-plain}"
  local runs="${CMUX_LAUNCH_COLD_RUNS:-10}" suite file test run status
  if [[ -z "${CMUX_LAUNCH_COLD_RUNS:-}" && " ${ui_cold[*]} " == *" LaunchColdLiveUITests "* ]]; then runs=20; fi
  [[ "$runs" =~ ^[0-9]+$ ]] && (( runs >= 1 && runs <= 30 )) || runs=10
  ui_cold_runs=$runs
  mkdir -p "$out/ui-cold"
  export CMUX_MOBILE_DURESS_PROFILE="${CMUX_MOBILE_DURESS_PROFILE:-off}"
  export CMUX_MOBILE_NET_PROFILE="${CMUX_MOBILE_NET_PROFILE:-off}"
  for suite in "${ui_cold[@]}"; do
    file="$(grep -lw "class ${suite%%/*}" cmux-next-ios/UITests/*.swift | head -1)"
    local tests=()
    if [[ "$suite" == */* ]]; then
      tests=("${suite#*/}")
    elif [[ -n "$file" ]]; then
      while IFS= read -r test; do tests+=("$test"); done < <(grep -oE 'func test[A-Za-z0-9_]*Cold\(' "$file" | sed -E 's/func (.*)\(/\1/')
    fi
    if [[ ${#tests[@]} -eq 0 ]]; then
      note "- cold UI suite $suite: no test*Cold methods found"; ui_status=1; continue
    fi
    for test in "${tests[@]}"; do
      for ((run = 1; run <= runs; run++)); do
        xcrun simctl shutdown "$ui_udid" >/dev/null 2>&1 || true
        # A run counts as cold only after a confirmed fresh boot; a failed transition is no sample.
        if ! sim_boot_and_wait "$ui_udid"; then
          ui_status=1; note "- cold $suite/$test run $run: simulator reboot failed, no sample"; continue
        fi
        local bundle="$work/ui-cold-${test}-${run}.xcresult"
        xcodebuild test-without-building "${ui_xcodebuild[@]}" -resultBundlePath "$bundle" \
          "-only-testing:CmuxMobileAppUITests/${suite%%/*}/$test" >"$work/ui-cold-${matrix_slug}-${test}-${run}.log" 2>&1
        status=$?
        keep_test_logs "$work/ui-cold-${matrix_slug}-${test}-${run}.log" "$bundle" "ui-cold/${matrix_slug}-${test}-${run}"
        (( status == 0 )) || { ui_status=$status; note "- cold $suite/$test run $run: exit $status"; }
        rm -rf "$bundle"
      done
    done
  done
  note "- cold UI suites ${ui_cold[*]}: $runs runs per test, one fresh boot each"
}

# ui_cold_matrix: cold live suites for every requested load x link profile. The
# cmux-duress link knob is the existing seeded cmux-fault shaper used by the
# duress replay generator. `idle,link=PROFILE` gives a shaped, otherwise idle,
# run when the caller asks for net= with duress=off.
# Rust builds here run from inside cmux-tui: rustup picks the toolchain from the current
# directory's rust-toolchain.toml (cmux-tui/rust-toolchain.toml), and --manifest-path does not
# count. From the repo root a worker with no rustup default fails ("rustup could not choose a
# version of cargo to run"; two Mac workers, 2026-11-24, steps 93ff6323 and
# 83a54e14 lost every duress= UI pass).
ui_cold_matrix() {
  local spec net effective slug dir t1
  local specs=() nets=()
  if [[ ${#duress_specs[@]} -gt 0 ]]; then specs=("${duress_specs[@]}"); else specs=(off); fi
  if [[ ${#net_profiles[@]} -gt 0 ]]; then nets=("${net_profiles[@]}"); else nets=(off); fi
  if [[ " ${specs[*]} " != " off " || " ${nets[*]} " != " off " ]]; then
    t1=$SECONDS
    if ! (cd cmux-tui && cargo build --release --quiet -p cmux-duress --no-default-features) >"$work/duress-build.log" 2>&1; then
      tail -40 "$work/duress-build.log"; cp "$work/duress-build.log" "$out/duress-build.log" 2>/dev/null || true
      note "- duress: cmux-duress did not build (duress-build.log)"; ui_status=1; return
    fi
    note "- duress: cmux-duress built in $((SECONDS - t1)) s"
  fi
  for net in "${nets[@]}"; do
    for spec in "${specs[@]}"; do
      effective="$spec"
      if [[ "$net" != off ]]; then
        if [[ "$spec" == off ]]; then effective="idle,link=$net"
        elif [[ "$spec" == *,link=* ]]; then effective="${spec%%,link=*},link=$net"
        else effective="$spec,link=$net"
        fi
      fi
      slug="${spec}+${net}"
      slug="$(printf '%s' "$slug" | tr ',=' '__')"
      export CMUX_MOBILE_DURESS_PROFILE="$spec" CMUX_MOBILE_NET_PROFILE="$net"
      if [[ "$effective" == off ]]; then
        xcrun simctl spawn "$ui_udid" defaults delete -g CmuxMobileDuress >/dev/null 2>&1 || true
      else
        dir="$work/duress/$slug"
        mkdir -p "$dir"
        if ! cmux-tui/target/release/cmux-duress gen --spec "$effective" --out "$dir" --repo "$root" >"$dir/gen.log" 2>&1; then
          cat "$dir/gen.log"; note "- cold $spec/$net: cmux-duress gen failed"; ui_status=1; continue
        fi
        mkdir -p "$out/duress/$slug"; cp "$dir/duress.json" "$dir/gen.log" "$out/duress/$slug/" 2>/dev/null || true
        xcrun simctl spawn "$ui_udid" defaults write -g CmuxMobileDuress "$dir"
      fi
      ui_cold_tests "$slug"
    done
  done
  xcrun simctl spawn "$ui_udid" defaults delete -g CmuxMobileDuress >/dev/null 2>&1 || true
}

# ui_duress_runs: the warm UI suites once per duress= SPEC (cmux-next-ios/design/duress-sim.md), after
# one build-for-testing, on the one simulator. cmux-duress writes each SPEC's replay files under
# $work/duress/SLUG (duress.json copied to $out/duress/SLUG); the simulator's global defaults name that folder (CmuxMobileDuress), which the
# DEBUG app reads at launch, so the benches need no change. off deletes the key: no duress.
ui_duress_runs() {
  local spec slug dir status bundle t1
  t1=$SECONDS
  compile_open "UI suites, build-for-testing"
  ui_status=0
  ui_build_for_testing "${ui_xcodebuild[@]}" || ui_status=$?
  compile_close
  note "- UI test build (build-for-testing, for duress= runs): exit $ui_status, $((SECONDS - t1)) s"
  if [[ $ui_status -ne 0 ]]; then
    tail -40 "$work/ui-build.log"; cp "$work/ui-build.log" "$out/ui-build.log" 2>/dev/null || true; return
  fi
  ui_action=test-without-building
  if [[ " ${duress_specs[*]} " != " off " ]]; then
    t1=$SECONDS
    if ! (cd cmux-tui && cargo build --release --quiet -p cmux-duress --no-default-features) >"$work/duress-build.log" 2>&1; then
      tail -40 "$work/duress-build.log"; cp "$work/duress-build.log" "$out/duress-build.log" 2>/dev/null || true
      note "- duress: cmux-duress did not build (duress-build.log)"; ui_status=1; return
    fi
    note "- duress: cmux-duress built in $((SECONDS - t1)) s"
  fi
  sim_boot_and_wait "$ui_udid"
  for spec in "${duress_specs[@]}"; do
    slug="$(printf '%s' "$spec" | tr ',=' '__')"
    # The replay files stay in the work folder (heavy's history is tens of MB); the artifact keeps
    # duress.json (the resolved knobs and counts) and gen.log.
    dir="$work/duress/$slug"
    if [[ "$spec" == off ]]; then
      xcrun simctl spawn "$ui_udid" defaults delete -g CmuxMobileDuress >/dev/null 2>&1 || true
      note "- duress $spec: no duress (CmuxMobileDuress unset)"
    else
      mkdir -p "$dir"
      t1=$SECONDS
      if ! cmux-tui/target/release/cmux-duress gen --spec "$spec" --out "$dir" --repo "$root" >"$dir/gen.log" 2>&1; then
        cat "$dir/gen.log"; note "- duress $spec: cmux-duress gen failed (duress/$slug/gen.log)"; ui_status=1; continue
      fi
      mkdir -p "$out/duress/$slug"; cp "$dir/duress.json" "$dir/gen.log" "$out/duress/$slug/" 2>/dev/null || true
      note "- duress $spec: $(tail -1 "$dir/gen.log") ($((SECONDS - t1)) s)"
      xcrun simctl spawn "$ui_udid" defaults write -g CmuxMobileDuress "$dir"
      [[ "$(xcrun simctl spawn "$ui_udid" defaults read -g CmuxMobileDuress 2>/dev/null)" == "$dir" ]] ||
        { note "- duress $spec: the simulator did not keep CmuxMobileDuress"; ui_status=1; continue; }
    fi
    bundle="$work/ui-duress-$slug.xcresult"
    t1=$SECONDS
    xcodebuild test-without-building "${ui_xcodebuild[@]}" -resultBundlePath "$bundle" \
      "${ui_suites[@]}" >"$work/ui-duress-$slug-test.log" 2>&1
    status=$?
    keep_test_logs "$work/ui-duress-$slug-test.log" "$bundle" "ui-duress-$slug"
    # The run named first is also the plain ui-* set, so the summary's readers keep working.
    if [[ ! -d "$work/ui.xcresult" ]]; then cp -R "$bundle" "$work/ui.xcresult"; cp "$work/ui-duress-$slug-test.log" "$work/ui-test.log"; fi
    note "- duress $spec: UI suites exit $status, $(cat "$out/ui-duress-$slug-tests-counts.txt" 2>/dev/null || echo "no result bundle"), $((SECONDS - t1)) s"
    (( status == 0 )) || ui_status=$status
  done
  xcrun simctl spawn "$ui_udid" defaults delete -g CmuxMobileDuress >/dev/null 2>&1 || true
}

# --- UI tests (test ui=...) -------------------------------------------------
if [[ $((${#ui_suites[@]} + ${#ui_cold[@]})) -gt 0 ]]; then
  t0=$SECONDS
  # A build of the app and its UI test bundle in $ui_config (config= above), on a new iPhone in the
  # default device set (xcodebuild sees no other), deleted by its UDID after.
  # CMUX_MOBILE_APPLE_SIGN_IN=YES shows Sign in with Apple, as the App Store
  # configurations and ios-review-gate.yml do: Debug hides it, so
  # AppReviewGateUITests failed here on every commit for want of the button.
  # CMUX_CI_SIM_WARM_OK=1: this iPhone may come already booted from the worker's warm pool (hq
  # build-fleet/cmd/worker/sim_warm.go), leased in seconds instead of made and booted; every boot below
  # tolerates a booted device.
  if [[ -n "${ui_boot_pid:-}" ]]; then
    ui_boot_rc=0
    wait "$ui_boot_pid" || ui_boot_rc=$?
    ui_boot_pid=""
    [[ ! -s "$work/ui-sim-boot.log" ]] || cat "$work/ui-sim-boot.log" >&2
    if [[ -z "${ui_udid:-}" && -s "$work/ui-sim-udid" ]]; then
      ui_udid="$(cat "$work/ui-sim-udid")"
    fi
  fi
  if [[ -z "${ui_udid:-}" ]]; then
    ui_udid="$(CMUX_CI_SIM_WARM_OK=1 sim_create "cmux-next-ios-sim-ui-${CMUX_CI_STEP_KEY:-local}" "$device_type" "$runtime")"
  fi
  recorder=""
  # Booted here, before any UI test, so the recording covers the whole run and XCUIDevice.appearance works
  # (sim_boot_appearance); the test runs use the booted device. The cold suites' reboots keep the prime.
  sim_boot_appearance "$ui_udid" "UI test"
  [[ $reduce_motion -eq 0 ]] || sim_boot_reduce_motion "$ui_udid" "UI test"
  if [[ -n "$parity_base" ]]; then
    # ux-parity: both runs see the same clock and bars, and start with no app data (a warm pool iPhone may
    # hold an earlier step's app).
    sim_boot_and_wait "$ui_udid"
    xcrun simctl status_bar "$ui_udid" override --time 9:41 --dataNetwork wifi --wifiMode active --wifiBars 3 \
      --cellularMode active --cellularBars 4 --operatorName "" --batteryState charged --batteryLevel 100 || true
    xcrun simctl uninstall "$ui_udid" "$bundle_id" >/dev/null 2>&1 || true
  fi
  ui_status=0
  if [[ -n "$ui_xctestrun" ]]; then
    # Built on another host (ui-build): its .xctestrun names the products beside it, no project or cache setup needed.
    ui_xcodebuild=(-xctestrun "$ui_xctestrun" -destination "id=$ui_udid,arch=arm64" -quiet)
    ui_action=test-without-building
  else
    ios_sim_compilation_cache_settings "$dd_root/dd-ui"
    ui_xcodebuild=(-project cmux-next-ios/CmuxMobileApp.xcodeproj -scheme CmuxMobileApp -configuration "$ui_config"
      -destination "id=$ui_udid,arch=arm64" -enableCodeCoverage NO -derivedDataPath "$dd_root/dd-ui"
      CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= CMUX_MOBILE_APPLE_SIGN_IN=YES -quiet
      ${sim_cache_settings[@]+"${sim_cache_settings[@]}"})
    if [[ "$ui_config" == Demo ]]; then
      # Demo builds the Swift packages as Release (no DEBUG): the app's DEBUG code would reference package
      # symbols that are not built (LaunchMarksProbe). The same conditions as the Demo app build above.
      ui_xcodebuild+=('SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) DEBUG CMUX_MOBILE_DEMO')
    fi
    ui_action=test
    # Built beside the Demo build: only the run is left. A failed prebuild builds again here (`test`).
    [[ "$ui_prebuild_status" != 0 ]] || ui_action=test-without-building
  fi
  if [[ $ui_profile -eq 0 && ${#ui_cold[@]} -gt 0 ]]; then
    # Cold suites run test-without-building once per fresh boot: built once, first.
    ui_t0=$SECONDS
    set +e
    compile_open "UI suites, build-for-testing"
    ui_status=0
    ui_build_for_testing "${ui_xcodebuild[@]}" || ui_status=$?
    compile_close
    set -e
    note "- UI test build (build-for-testing, for the cold suites): exit $ui_status, $((SECONDS - ui_t0)) s"
    if [[ $ui_status -ne 0 ]]; then
      tail -40 "$work/ui-build.log"
      cp "$work/ui-build.log" "$out/ui-build.log" 2>/dev/null || true
    else
      ui_action=test-without-building
    fi
  fi
  if [[ $ui_profile -eq 1 ]]; then
    # Built first, so the tests launch the app soon after the profile starts.
    ui_t0=$SECONDS
    set +e
    compile_open "UI suites, build-for-testing"
    ui_status=0
    ui_build_for_testing "${ui_xcodebuild[@]}" || ui_status=$?
    compile_close
    set -e
    note "- UI test build (build-for-testing, before the profile): exit $ui_status, $((SECONDS - ui_t0)) s"
    if [[ $ui_status -ne 0 ]]; then
      tail -40 "$work/ui-build.log"
      cp "$work/ui-build.log" "$out/ui-build.log" 2>/dev/null || true
      profile_fail "the UI tests did not build, nothing was recorded (ui-build.log)"
    else
      ui_action=test-without-building
      ui_profile_start
    fi
  fi
  ui_video_rec_out="$out/ui-video.mp4"
  ui_video_stage_dir=""
  if [[ $ui_video -eq 1 ]]; then
    if declare -F sim_path_on_boot_volume >/dev/null 2>&1 && ! sim_path_on_boot_volume "$out"; then
      ui_video_io_root="$(sim_io_root)"
      mkdir -p "$ui_video_io_root"
      ui_video_stage_dir="$(mktemp -d "${ui_video_io_root%/}/cmux-sim-uivideo.XXXXXX")"
      ui_video_rec_out="$ui_video_stage_dir/ui-video.mp4"
    fi
    xcrun simctl io "$ui_udid" recordVideo $(sim_display "$ui_udid") --codec h264 --force "$ui_video_rec_out" >"$work/ui-video.log" 2>&1 &
    recorder=$!
    # The wall-clock time of the recording's first frame, for scripts/mobile-bench/cut.py: simctl prints
    # "Recording started" once it writes frames (bounded: 10 s). Without that line the time is the launch's,
    # marked source=launch so a reader knows it is early by the recorder's start-up.
    # Read every 10 ms, so the stamp is within about 10 ms of the line.
    python3 -c '
import sys, time
log, t0 = sys.argv[1], time.time()
while time.time() - t0 < 10:
    try:
        if "Recording started" in open(log, errors="replace").read():
            print(f"MOBILEBENCH video-start t={time.time():.3f} source=recorder")
            sys.exit(0)
    except OSError:
        pass
    time.sleep(0.01)
print(f"MOBILEBENCH video-start t={t0:.3f} source=launch")
' "$work/ui-video.log" >"$out/ui-video-start.txt" || true
  fi
  set +e
  ui_t0=$SECONDS
  if [[ $ui_status -eq 0 && ${#duress_specs[@]} -gt 0 && ${#ui_cold[@]} -eq 0 ]]; then
    ui_duress_runs
  elif [[ $ui_status -eq 0 && ${#ui_suites[@]} -gt 0 ]]; then
    xcodebuild "$ui_action" "${ui_xcodebuild[@]}" -resultBundlePath "$work/ui.xcresult" \
      "${ui_suites[@]}" >"$work/ui-test.log" 2>&1
    ui_status=$?
  fi
  if [[ $ui_status -eq 0 && ${#ui_cold[@]} -gt 0 ]]; then
    if [[ ${#duress_specs[@]} -gt 0 || ${#net_profiles[@]} -gt 0 ]]; then
      ui_cold_matrix
    else
      ui_cold_tests plain
    fi
  fi
  if [[ -n "$parity_base" ]]; then
    # ux-parity's base run: the same UI test products, their target app pointed at the base app, on this
    # iPhone with the head's app (and its data) removed first.
    parity_status=0
    # The newest: a kept DerivedData can still hold an older SDK's .xctestrun.
    parity_xctestrun="$(ls -t "$dd_root/dd-ui/Build/Products/"*iphonesimulator*.xctestrun 2>/dev/null | head -n 1 || true)"
    if [[ $ui_status -ne 0 ]]; then
      note "- ux-parity: the head's UI run exited $ui_status; no base run"
      parity_status=1
    elif [[ -z "$parity_xctestrun" || -z "$base_app" ]] ||
      ! python3 -I scripts/ci/ios_ux_parity.py retarget "$parity_xctestrun" "$work/parity-base.xctestrun" "$base_app"; then
      note "- ux-parity: could not point the UI test products at the base app (xctestrun '${parity_xctestrun:-none}')"
      parity_status=1
    else
      xcrun simctl uninstall "$ui_udid" "$bundle_id" >/dev/null 2>&1 || true
      parity_t0=$SECONDS
      xcodebuild test-without-building -xctestrun "$work/parity-base.xctestrun" -destination "id=$ui_udid,arch=arm64" \
        -quiet -resultBundlePath "$work/ui-base.xcresult" "${ui_suites[@]}" >"$work/ui-base-test.log" 2>&1
      parity_base_exit=$?
      note "- ux-parity base run (${parity_base:0:12}): exit $parity_base_exit, $((SECONDS - parity_t0)) s"
      [[ $parity_base_exit -eq 0 ]] || parity_status=1
    fi
  fi
  ui_seconds=$((SECONDS - ui_t0))
  if [[ -n "$recorder" ]]; then
    # recordVideo finishes the file on SIGINT.
    kill -INT "$recorder" 2>/dev/null
    wait "$recorder"
    if [[ -n "${ui_video_stage_dir:-}" ]]; then
      [[ ! -f "$ui_video_rec_out" ]] || mv -f "$ui_video_rec_out" "$out/ui-video.mp4" || true
      rm -rf "$ui_video_stage_dir"
      ui_video_stage_dir=""
    fi
    ui_video_raw_size="$(du -h "$out/ui-video.mp4" 2>/dev/null | cut -f1 || echo missing)"
    note "- UI test video: ui-video.mp4 ($ui_video_raw_size)"
    ffmpeg_bin="$(command -v ffmpeg || true)"
    [[ -n "$ffmpeg_bin" || ! -x /opt/homebrew/bin/ffmpeg ]] || ffmpeg_bin=/opt/homebrew/bin/ffmpeg
    if [[ -s "$out/ui-video.mp4" && -n "$ffmpeg_bin" ]]; then
      # Threads at the step's granted cores (CMUX_CI_CPU_BUDGET, from the fleet worker), not one per host core: the
      # simulator cores budget does not count this encode. Same cap in flicker-check.py's decode.
      # Downsample to constant 15 fps (CMUX_IOS_SIM_VIDEO_SMALL_FPS): simctl recordVideo writes 60 fps VFR MP4s
      # that took 102-206 s to decode/scale/encode with libx264 on busy Macs and hit FFmpeg MP4 muxer errors
      # ("Not yet implemented") on long runs. Skipping the H.264 deblocking loop filter (-skip_loop_filter all)
      # and non-reference B-frames when downsampling to <=20 fps (-skip_frame noref), multi-threaded fast_bilinear
      # scaling, and hardware h264_videotoolbox on macOS (with automatic fallback to libx264) cut transcode wall
      # time ~1.8-2x and CPU burn ~2.5-3x; bounded so a bad recording never holds a Mac.
      video_threads="${CMUX_CI_CPU_BUDGET:-0}"
      [[ "$video_threads" =~ ^[1-9][0-9]*$ ]] || video_threads="$(sysctl -n hw.ncpu 2>/dev/null || echo 4)"
      video_small_fps="${CMUX_IOS_SIM_VIDEO_SMALL_FPS:-15}"
      [[ "$video_small_fps" =~ ^[1-9][0-9]*$ ]] || video_small_fps=15
      video_small_preset="${CMUX_IOS_SIM_VIDEO_SMALL_PRESET:-veryfast}"
      video_small_vt_q="${CMUX_IOS_SIM_VIDEO_SMALL_VT_Q:-35}"
      [[ "$video_small_vt_q" =~ ^[1-9][0-9]*$ ]] || video_small_vt_q=35
      video_small_gop=$((video_small_fps * 10))
      video_encoder="${CMUX_IOS_SIM_VIDEO_ENCODER:-auto}"
      ffmpeg_timeout="${CMUX_IOS_SIM_FFMPEG_TIMEOUT_S:-300}"
      [[ "$ffmpeg_timeout" =~ ^[1-9][0-9]*$ ]] || ffmpeg_timeout=300
      ffmpeg_in_flags=(-skip_loop_filter all)
      if (( video_small_fps <= 20 )); then
        ffmpeg_in_flags+=(-skip_frame noref)
      fi
      ffmpeg_vf="fps=${video_small_fps},scale=540:-2:flags=fast_bilinear"
      use_vt=0
      if [[ "$video_encoder" == h264_videotoolbox ]] ||
         [[ "$video_encoder" == auto && "$(uname -s 2>/dev/null || true)" == Darwin ]]; then
        use_vt=1
      fi
      ffmpeg_t0=$SECONDS
      ffmpeg_rc=0
      ffmpeg_used_encoder="libx264"
      if [[ $use_vt -eq 1 ]]; then
        ffmpeg_used_encoder="h264_videotoolbox"
        perl -e '$t=shift; defined($p=fork) or die qq(fork $!); if(!$p){setpgrp; exec @ARGV or die qq(exec $ARGV[0]: $!)} $SIG{$_}=sub{kill KILL=>-$p,$p; exit 142} for qw(ALRM INT TERM HUP); alarm $t; waitpid $p,0; exit($?&127 ? 128+($?&127) : $?>>8)' \
          "$ffmpeg_timeout" "$ffmpeg_bin" -v error -y "${ffmpeg_in_flags[@]}" -threads "$video_threads" \
          -i "$out/ui-video.mp4" -filter_threads "$video_threads" -vf "$ffmpeg_vf" \
          -c:v h264_videotoolbox -q:v "$video_small_vt_q" -g "$video_small_gop" -profile:v main \
          -pix_fmt yuv420p -an -movflags +faststart "$out/ui-video-small.mp4" </dev/null || ffmpeg_rc=$?
      fi
      if [[ $use_vt -eq 0 || ( ( $ffmpeg_rc -ne 0 || ! -s "$out/ui-video-small.mp4" ) && $ffmpeg_rc -ne 142 ) ]]; then
        if [[ $use_vt -eq 1 ]]; then
          rm -f "$out/ui-video-small.mp4"
        fi
        ffmpeg_rem=$((ffmpeg_timeout - (SECONDS - ffmpeg_t0)))
        if (( ffmpeg_rem < 1 )); then
          ffmpeg_rc=142
        else
          ffmpeg_rc=0
          ffmpeg_used_encoder="libx264"
          perl -e '$t=shift; defined($p=fork) or die qq(fork $!); if(!$p){setpgrp; exec @ARGV or die qq(exec $ARGV[0]: $!)} $SIG{$_}=sub{kill KILL=>-$p,$p; exit 142} for qw(ALRM INT TERM HUP); alarm $t; waitpid $p,0; exit($?&127 ? 128+($?&127) : $?>>8)' \
            "$ffmpeg_rem" "$ffmpeg_bin" -v error -y "${ffmpeg_in_flags[@]}" -threads "$video_threads" \
            -i "$out/ui-video.mp4" -filter_threads "$video_threads" -vf "$ffmpeg_vf" \
            -c:v libx264 -preset "$video_small_preset" -threads "$video_threads" \
            -crf 30 -pix_fmt yuv420p -an -movflags +faststart "$out/ui-video-small.mp4" </dev/null || ffmpeg_rc=$?
        fi
      fi
      if [[ $ffmpeg_rc -eq 0 && -s "$out/ui-video-small.mp4" ]]; then
        note "- UI test video, small copy: ui-video-small.mp4 ($(du -h "$out/ui-video-small.mp4" | cut -f1), $((SECONDS - ffmpeg_t0)) s, $ffmpeg_used_encoder)"
      elif [[ $ffmpeg_rc -eq 142 ]]; then
        rm -f "$out/ui-video-small.mp4"
        note "- UI test video, small copy: ffmpeg timed out after ${ffmpeg_timeout} s, none"
      else
        rm -f "$out/ui-video-small.mp4"
        note "- UI test video, small copy: ffmpeg failed, none"
      fi
    elif [[ -s "$out/ui-video.mp4" ]]; then
      note "- UI test video, small copy: no ffmpeg on this host, none"
    fi
    # Layout shifts in the recording (Leo, 2026-11-24: "this on reviving had tons of layout shifts"): blocks that
    # jump in one frame, blinks and staggered settles, as ui-video.mp4.shifts.json and a table in the notes.
    # A report, never this step's failure; the seeded recordings in CI are what gate the detector.
    # Skipped in slim mode (ios_verify.py reads only screenshots and ui-video-small.mp4; pure-Python 60 fps pixel
    # analysis on 46k-248k frame multi-suite shards burned 6-31 min per shard and timed out long runs). Set
    # CMUX_IOS_SIM_SHIFTS=1 (or omit slim) to run it; bounded by CMUX_IOS_SIM_SHIFTS_TIMEOUT_S.
    if [[ -s "$out/ui-video.mp4" && -n "$ffmpeg_bin" ]]; then
      if [[ "$ui_slim" == 1 && "${CMUX_IOS_SIM_SHIFTS:-0}" != 1 ]]; then
        note "- UI test video, layout shifts: skipped (slim; set CMUX_IOS_SIM_SHIFTS=1 or omit slim for ui-video-shifts.md)"
      else
        shifts_timeout="${CMUX_IOS_SIM_SHIFTS_TIMEOUT_S:-300}"
        [[ "$shifts_timeout" =~ ^[1-9][0-9]*$ ]] || shifts_timeout=300
        shifts_rc=0
        PATH="$(dirname "$ffmpeg_bin"):$PATH" perl -e '$t=shift; defined($p=fork) or die qq(fork $!); if(!$p){setpgrp; exec @ARGV or die qq(exec $ARGV[0]: $!)} $SIG{$_}=sub{kill KILL=>-$p,$p; exit 142} for qw(ALRM INT TERM HUP); alarm $t; waitpid $p,0; exit($?&127 ? 128+($?&127) : $?>>8)' \
          "$shifts_timeout" python3 -I scripts/cmux-next/recording-shifts-report.py "$out/ui-video.mp4" \
          --title "Layout shifts in ui-video.mp4" >"$out/ui-video-shifts.md" 2>"$work/ui-video-shifts.log" || shifts_rc=$?
        if [[ $shifts_rc -eq 142 ]]; then
          note "- UI test video, layout shifts: timed out after ${shifts_timeout} s (see ui-video-shifts.log)"
        else
          note "- UI test video, layout shifts (ui-video-shifts.md): $(grep -m1 '^| `' "$out/ui-video-shifts.md" 2>/dev/null || echo "not read, see ui-video-shifts.log")"
        fi
        cp "$work/ui-video-shifts.log" "$out/" 2>/dev/null || true
      fi
    fi
    # Drop the redundant 1+ GB raw ui-video.mp4 once ui-video-small.mp4 succeeded and layout-shift
    # analysis (if enabled) has finished reading it, so evidence.zip stays ~25 MB instead of 1.3 GB.
    # Keep ui-video.mp4 as fallback when transcode failed/skipped or when CMUX_IOS_SIM_KEEP_RAW_VIDEO=1.
    if [[ -s "$out/ui-video-small.mp4" && -f "$out/ui-video.mp4" && "${CMUX_IOS_SIM_KEEP_RAW_VIDEO:-0}" != 1 ]]; then
      ui_video_dropped_kb="$(du -k "$out/ui-video.mp4" 2>/dev/null | awk '{print $1}' || true)"
      rm -f "$out/ui-video.mp4"
      note "- UI test video, raw copy: dropped ui-video.mp4 ($ui_video_raw_size; superseded by ui-video-small.mp4; set CMUX_IOS_SIM_KEEP_RAW_VIDEO=1 to keep)"
    fi
  fi
  if [[ $ui_profile -eq 1 ]]; then
    ui_profile_finish
  fi
  set -e
  xcrun simctl shutdown "$ui_udid" >/dev/null 2>&1 || true
  xcrun simctl delete "$ui_udid" >/dev/null 2>&1 || true
  ui_udid=""
  keep_test_logs "$work/ui-test.log" "$work/ui.xcresult" ui
  if [[ ${#ui_suites[@]} -gt 0 && -d "$work/ui.xcresult" ]] && ! python3 -I scripts/ci/ios_sim_test_filter.py "$out/ui-tests.json" "${ui_suites[@]}" | tee "$out/ui-filter.txt"; then
    note "- UI filter selected no test: $(grep '^test filter: FAIL' "$out/ui-filter.txt" | tr '\n' ' ')"
    [[ $ui_status -ne 0 ]] || ui_status=1
  fi
  # An item whose tests skipped themselves (XCTSkip, by design) is said as a skip, never as a filter miss.
  sed -n 's/^test filter: skipped: /- UI filter: skipped, not missing: /p' "$out/ui-filter.txt" 2>/dev/null | tee -a "$summary" || true
  grep -h "^FAILED:" -A3 "$out/ui-tests-failures.txt" 2>/dev/null || true
  # Bash 3.2 treats an empty array as unset under nounset (warm-only or cold-only).
  note "- UI tests ${ui_suites[*]-} ${ui_cold[*]-}: exit $ui_status, $(cat "$out/ui-tests-counts.txt" 2>/dev/null || echo "no result bundle"), xcodebuild $ui_action $ui_seconds s, $((SECONDS - t0)) s in all"
  if [[ -n "$parity_base" && -d "$work/ui-base.xcresult" ]]; then
    keep_test_logs "$work/ui-base-test.log" "$work/ui-base.xcresult" ui-base
    set +e
    python3 -I scripts/ci/ios_ux_parity.py --base "$out/ui-base-attachments" --head "$out/ui-attachments" \
      --out "$out/ux-parity" --base-ref "$parity_base" --head-ref "$(git rev-parse HEAD)" >"$work/ux-parity.log" 2>&1
    parity_compare=$?
    set -e
    cat "$work/ux-parity.log"
    note ""
    if [[ -s "$out/ux-parity/REPORT.md" ]]; then
      while IFS= read -r line; do note "$line"; done <"$out/ux-parity/REPORT.md"
    else
      note "- ux-parity: no report ($(tail -n 1 "$work/ux-parity.log"))"
    fi
    [[ $parity_compare -eq 0 ]] || parity_status=1
  elif [[ -n "$parity_base" ]]; then
    note "- ux-parity: FAIL, the base run left no result bundle"
    parity_status=1
  fi
  # Launch marks (LaunchTTIUITests): every LAUNCHTTI line, and per flow and phase the p50 of each span.
  if ! python3 -I scripts/ci/ios_launch_samples.py "$out" --cold-runs "${ui_cold_runs:-10}" \
    --suites ${ui_suites[@]+"${ui_suites[@]}"} ${ui_cold[@]+"${ui_cold[@]}"}; then
    note "- ERROR: launch measurements are missing or invalid; see launch-tti-error.txt and the attachment export logs."
    ui_status=1
  fi
  if [[ -s "$out/launch-tti.jsonl" ]]; then
    python3 - "$out/launch-tti.jsonl" <<'PY' | while IFS= read -r line; do note "$line"; done
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1]) if line.strip()]
groups = {}
for row in rows:
    groups.setdefault((row["flow"], row["phase"]), []).append(row)
print("- Launch to first interaction (LaunchTTIUITests, ms since process start, p50 [min-max], n):")
for (flow, phase), items in sorted(groups.items()):
    parts = []
    for key in ["first_frame", "shell_frame", "list_ms", "open_ms", "echo_ms", "tti_ms"]:
        values = sorted(item[key] for item in items if key in item)
        if values:
            parts.append("%s %.0f [%.0f-%.0f]" % (key, values[len(values) // 2], values[0], values[-1]))
    print("  - %s %s (n=%d): %s" % (flow, phase, len(items), ", ".join(parts)))
PY
  fi
  if compgen -G "$out/ui-cold/*-console.txt" >/dev/null; then
    python3 - "$out/ui-cold" <<'PY' | while IFS= read -r line; do note "$line"; done
import json, pathlib, re, statistics, sys
rows = []
for path in sorted(pathlib.Path(sys.argv[1]).glob("*-console.txt")):
    for line in path.read_text(errors="replace").splitlines():
        match = re.search(r"LAUNCHCOLDLIVE (\{.*\})", line)
        if match:
            try: rows.append(json.loads(match.group(1)))
            except json.JSONDecodeError: pass
groups = {}
for row in rows:
    groups.setdefault((row.get("net", "off"), row.get("load", "off"), row.get("flow", "?")), []).append(row)
print("- Live cold launch marks (ms since process start, p50/p90, n):")
print("  - Limits: the terminal flow is the mock session (no Mac, no network: its link time is not in these rows);"
      " cold is a cold process and a freshly booted simulator, not a cold disk (the host's file cache stays warm).")
for (net, load, flow), items in sorted(groups.items()):
    parts = []
    for key in ("first_frame", "chat_first_row_frame", "terminal_first_row_frame"):
        values = sorted(float(item[key]) for item in items if isinstance(item.get(key), (int, float)))
        if values:
            p50 = values[len(values) // 2]
            p90 = values[min(len(values) - 1, int(len(values) * .9))]
            parts.append("%s %.0f/%.0f" % (key, p50, p90))
    print("  - net=%s load=%s flow=%s n=%d: %s" % (net, load, flow, len(items), ", ".join(parts)))
PY
    if [[ " ${ui_cold[*]} " == *" LaunchColdLiveUITests "* ]] &&
       ! grep -Rqs 'LAUNCHCOLDLIVE {' "$out/ui-cold"; then
      note "- ERROR: LaunchColdLiveUITests produced no live samples; check paired workspace environment and daemon connection"
      ui_status=1
    fi
  fi
fi

# --- Chief layout benchmark -------------------------------------------------
if [[ "$mode" == chief-live-perf || "$mode" == chief-live-perf-baseline ]]; then
  perf_udid="$(sim_create "cmux-chief-perf-${CMUX_CI_STEP_KEY:-local}" "$device_type" "$runtime")"
  [[ $reduce_motion -eq 0 ]] || sim_boot_reduce_motion "$perf_udid" "Chief benchmark"
  perf_flags=('SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited)')
  if [[ "$mode" == chief-live-perf-baseline ]]; then
    perf_flags=('SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) CMUX_CHIEF_LIVE_BASELINE')
  fi
  note "## Chief live layout ($mode): three runs, one warm-up + three samples per run"
  note "- harness sha256: $(shasum -a 256 cmux-next-ios/CmuxMobileKit/Tests/CmuxMobileChiefTests/ChiefLiveLayoutPerformanceTests.swift | awk '{print $1}')"
  perf_status=0
  # One build-for-testing, then each run is test-without-building on its products (the build/test split,
  # ask-8897af0345): three build-and-test runs each re-checked the whole package graph first.
  perf_xcb=(-scheme CmuxMobileKit-Package -destination "id=$perf_udid,arch=arm64"
    -enableCodeCoverage NO -parallel-testing-enabled NO
    -only-testing:CmuxMobileChiefTests/ChiefLiveLayoutPerformanceTests
    -derivedDataPath "$dd_root/dd-chief-perf" CODE_SIGNING_ALLOWED=NO "${perf_flags[@]}")
  set +e
  perf_build_t0=$SECONDS
  compile_open "Chief benchmark, build-for-testing"
  (cd cmux-next-ios/CmuxMobileKit && xcodebuild build-for-testing "${perf_xcb[@]}") > "$out/bench/chief-live-build.log" 2>&1
  perf_build_status=$?
  compile_close
  set -e
  note "- build-for-testing: exit $perf_build_status, $((SECONDS - perf_build_t0)) s"
  if [[ "$perf_build_status" -ne 0 ]]; then
    tail -60 "$out/bench/chief-live-build.log"
    perf_status=$perf_build_status
  fi
  for run in 1 2 3; do
    [[ "$perf_status" -eq 0 ]] || break
    # TEST_RUNNER_ forwards this opt-in to the simulator test process. No
    # controller env allowlist change is needed: the mode owns the setting.
    # Keep one simulator and DerivedData for all runs; only the result path varies.
    set +e
    (cd cmux-next-ios/CmuxMobileKit && TEST_RUNNER_CMUX_CHIEF_LIVE_PERF=1 TEST_RUNNER_SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH=1 xcodebuild test-without-building \
      "${perf_xcb[@]}" -resultBundlePath "$out/bench/chief-live-$run.xcresult") > "$out/bench/chief-live-$run.log" 2>&1
    run_status=$?
    set -e
    note "- run $run: xcodebuild exit $run_status"
    if [[ "$run_status" -ne 0 ]]; then
      tail -60 "$out/bench/chief-live-$run.log"
      perf_status=$run_status
      break
    fi
    xcrun xcresulttool get log --type console --path "$out/bench/chief-live-$run.xcresult" \
      > "$out/bench/chief-live-$run-console.log" 2>/dev/null || true
    if ! grep -h 'CHIEF_LIVE_LAYOUT main_thread_ms_per_1000_tokens=' "$out/bench/chief-live-$run.log" "$out/bench/chief-live-$run-console.log" \
      > "$out/bench/chief-live-$run.txt"; then
      note "- ERROR: run $run produced no measurement; a skipped test is not a benchmark pass. See its log and xcresult."
      perf_status=1
      break
    fi
    cat "$out/bench/chief-live-$run.txt" | tee -a "$summary"
  done
  xcrun simctl shutdown "$perf_udid" >/dev/null 2>&1 || true
  xcrun simctl delete "$perf_udid" >/dev/null 2>&1 || true
  perf_udid=""
fi

# --- Benchmarks -------------------------------------------------------------
if [[ "$mode" == bench || "$mode" == all ]]; then
  corpus="$work/corpus"
  mkdir -p "$corpus"
  # A 6 MB real text file: this checkout's Swift sources.
  # head closes the pipe early; the SIGPIPE upstream is expected (pipefail).
  { git ls-files -z '*.swift' | xargs -0 cat 2>/dev/null | head -c 6000000 > "$corpus/big.txt"; } || true
  [[ -s "$corpus/big.txt" ]] || { echo "error: empty benchmark corpus" >&2; exit 1; }
  # Record each workload through a real PTY at a phone-like grid (50 x 45).
  record() { # name, command...
    local name=$1; shift
    local start end
    start=$(python3 -c 'import time; print(time.time())')
    TERM=xterm-256color script -q "$corpus/$name.typescript" sh -c "stty rows 45 cols 50; $*" </dev/null >/dev/null 2>&1 || true
    end=$(python3 -c 'import time; print(time.time())')
    python3 - "$corpus/$name.typescript" "$start" "$end" > "$corpus/$name.rate" <<'PY'
import os, sys
size = os.path.getsize(sys.argv[1]); secs = max(float(sys.argv[3]) - float(sys.argv[2]), 0.05)
print(f"{min(size * 8 / secs / 1e6, 50.0):.3f} {size} {secs:.2f}")
PY
  }
  record cat "cat '$corpus/big.txt'"
  cat > "$corpus/scroll.vim" <<'VIM'
set number
set filetype=c
syntax on
for i in range(1500)
  execute "normal! \<C-e>"
  redraw
endfor
qa!
VIM
  record vim "vim -u NONE -i NONE -N -n -S '$corpus/scroll.vim' '$corpus/big.txt'"
  if command -v htop >/dev/null; then top_cmd="htop -d 10"; top_name="htop"; else top_cmd="top -s 1"; top_name="top (htop not installed)"; fi
  # In the foreground (a background job is stopped by SIGTTOU when it sets the
  # tty mode); the alarm survives exec and ends it after 12 s.
  record top "perl -e '\$t=shift; defined(\$p=fork) or die qq(fork \$!); if(!\$p){setpgrp; exec @ARGV or die qq(exec \$ARGV[0]: \$!)} \$SIG{\$_}=sub{kill KILL=>-\$p,\$p; exit 142} for qw(ALRM INT TERM HUP); alarm \$t; waitpid \$p,0; exit(\$?&127 ? 128+(\$?&127) : \$?>>8)' 12 $top_cmd"
  note ""
  note "## Flood benchmark (Demo build, in-app TerminalFloodBench, fake Mac daemon, real DaemonClient + Ghostty renderer)"
  note ""
  note "| Workload | Bytes | Replay Mbit/s | Main CPU ms/s | App CPU ms/s | Frames/s | Frame p50 / p95 / max ms | Echo p50 / p90 / max ms | Idle echo p50 / p90 ms | Drain ms |"
  note "| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |"
  for name in cat vim top; do
    read -r mbps size _secs < "$corpus/$name.rate"
    simctl launch "$udid" "$bundle_id" -CmuxMobileFloodBench -CmuxMobileFloodBenchFile "$corpus/$name.typescript" \
      -CmuxMobileFloodBenchMbps "$mbps" -CmuxMobileFloodBenchSeconds 10 >/dev/null
    data="$(simctl get_app_container "$udid" "$bundle_id" data)"
    result="$data/Documents/flood-bench.json"
    rm -f "$result"
    # Screens at fixed points of the run (3 s idle, 10 s flood, 6 s after): bounded delays, not a sync.
    sleep 9; simctl io "$udid" screenshot "$out/screens/$name-flood.png" >/dev/null
    deadline=$((SECONDS + 60))
    until [[ -s "$result" ]] || (( SECONDS > deadline )); do sleep 1; done
    simctl io "$udid" screenshot "$out/screens/$name-after.png" >/dev/null
    simctl terminate "$udid" "$bundle_id" >/dev/null 2>&1 || true
    if [[ ! -s "$result" ]]; then note "| $name | $size | $mbps | no result (timed out) | | | | | | |"; continue; fi
    cp "$result" "$out/bench/$name.json"
    python3 - "$out/bench/$name.json" "$name" "$size" "$mbps" >> "$summary" <<'PY'
import json, sys
s = json.load(open(sys.argv[1]))["summary"]; f = s["flood"]; i = s.get("idle", {})
print(f"| {sys.argv[2]} | {int(sys.argv[3]):,} | {float(sys.argv[4]):.2f} | {f['mainCPUmsPerSecondAvg']} | {f.get('processCPUmsPerSecondAvg', '-')} | "
      f"{f['presentsPerSecondAvg']:.0f} | {f.get('frameIntervalP50ms', '-')} / {f.get('frameIntervalP95ms', '-')} / {f.get('frameIntervalMaxms', '-')} | "
      f"{f['echoP50ms']} / {f['echoP90ms']} / {f['echoMaxms']} | {i.get('echoP50ms', '-')} / {i.get('echoP90ms', '-')} | {s['drainAfterStopMs']:.0f} |")
PY
  done
  note ""
  note "Workload top ran: $top_name. Recordings: 50 columns x 45 rows; replayed in a loop for 10 s at the rate the program wrote them (capped at 50 Mbit/s)."
  tail -n +1 "$summary" | tail -8
fi

# --- Screens ----------------------------------------------------------------
if [[ "$mode" == shots ]]; then
  t0=$SECONDS
  # Setup marked complete, so a deep link lands on its screen instead of "Choose a space".
  simctl spawn "$udid" defaults write "$bundle_id" cmuxMobile.setupComplete -bool YES
  note ""
  note "## Screens (mock data, DEBUG launch arguments)"
  note ""
  if [[ "$clean_status_bar" == 1 ]]; then
    # Apple's clean status bar (9:41, full signal, Wi-Fi and battery): App Store screenshots and statusbar=clean.
    simctl status_bar "$udid" override --time 9:41 --dataNetwork wifi --wifiMode active --wifiBars 3 \
      --cellularMode active --cellularBars 4 --operatorName "" --batteryState charged --batteryLevel 100
    if [[ "$appstore" == 1 ]]; then
      note "- App Store screenshots: ${device_type##*.}, status bar overridden (9:41, full signal and battery)"
    else
      note "- ${device_type##*.}, status bar overridden (9:41, full signal and battery)"
    fi
  fi
  for scene in "${scenes[@]}"; do
    name="${scene%%=*}"
    [[ "$name" =~ ^[A-Za-z0-9._-]+$ && "$scene" == *=?* ]] || { note "- skipped scene '$scene': want name=WORD,WORD,..."; continue; }
    IFS=',' read -r -a words < <(printf '%s\n' "${scene#*=}")
    envs=(SIMCTL_CHILD_CMUX_MOBILE_MOCK_AUTH=1)
    args=()
    wait_s="${CMUX_NEXT_IOS_SHOT_WAIT:-5}"
    for w in ${words[@]+"${words[@]}"}; do
      if [[ ${#args[@]} -eq 0 && "$w" =~ ^SHOT_WAIT=([1-9]|[1-5][0-9]|60)$ ]]; then wait_s="${w#SHOT_WAIT=}"
      elif [[ ${#args[@]} -eq 0 && "$w" =~ ^[A-Z_][A-Z0-9_]*= ]]; then envs+=("SIMCTL_CHILD_$w"); else args+=("$w"); fi
    done
    for look in dark light; do
      simctl ui "$udid" appearance "$look" >/dev/null 2>&1 || true
      env "${envs[@]}" xcrun simctl --set "$sims" launch "$udid" "$bundle_id" ${args[@]+"${args[@]}"} >/dev/null
      # A bounded wait for the scene to draw; demo drivers have no signal to wait on.
      sleep "$wait_s"
      simctl io "$udid" screenshot "$out/screens/$name-$look.png" >/dev/null
      simctl terminate "$udid" "$bundle_id" >/dev/null 2>&1 || true
      if [[ "$appstore" == 1 ]]; then
        size="$(sips -g pixelWidth -g pixelHeight "$out/screens/$name-$look.png" | awk '/pixelWidth/ { w = $2 } /pixelHeight/ { h = $2 } END { print w "x" h }')"
        [[ "$size" == 1320x2868 || "$size" == 1290x2796 ]] ||
          { note "- $name-$look: $size is not a 6.9\" iPhone portrait size (1320x2868 or 1290x2796)"; exit 1; }
        # App Store Connect refuses an alpha channel; simctl writes RGBA even when every pixel is opaque.
        python3 -I scripts/ci/png_opaque.py "$out/screens/$name-$look.png" ||
          { note "- $name-$look: could not drop its alpha channel"; exit 1; }
      fi
    done
    note "- $name: screens/$name-dark.png, screens/$name-light.png"
  done
  simctl ui "$udid" appearance dark >/dev/null 2>&1 || true
  note "- screens: $((SECONDS - t0)) s"
fi

# --- theme-relaunch: the cached Mac theme across relaunch --------------------
if [[ "$mode" == theme-relaunch ]]; then
  t0=$SECONDS
  tr_dir="$out/theme-relaunch"
  tr_small="$work/theme-relaunch-small"
  mkdir -p "$tr_dir" "$tr_small"
  simctl spawn "$udid" defaults write "$bundle_id" cmuxMobile.setupComplete -bool YES
  tr_data="$(simctl get_app_container "$udid" "$bundle_id" data)"
  tr_cache="$tr_data/Library/Application Support/cmux-mac-appearance"
  tr_launch() { env SIMCTL_CHILD_CMUX_MOBILE_MOCK_AUTH=1 xcrun simctl --set "$sims" launch "$udid" "$bundle_id" "$@" >/dev/null; }
  tr_shot() { simctl io "$udid" screenshot "$1" >/dev/null 2>&1 || true; }
  tr_digest() { if [[ -f "$tr_cache/appearance.json" ]]; then shasum -a 256 "$tr_cache/appearance.json" | awk '{ print substr($1, 1, 16) }'; else echo none; fi; }
  note ""
  note "## Mac theme across relaunch (mock data, no Mac)"
  note ""
  rm -rf "$tr_cache"
  # The stock reference: no theme was ever applied on this install.
  tr_launch
  sleep 6
  tr_shot "$tr_dir/stock.png"
  simctl terminate "$udid" "$bundle_id" >/dev/null 2>&1 || true
  # The themed reference: a dark Mac theme with a wallpaper, applied and kept (CmuxMobileMacTheme.apply).
  tr_launch -cmux-mobile-mac-appearance mocha-wallpaper
  for _ in $(seq 40); do
    [[ -f "$tr_cache/appearance.json" ]] && ls "$tr_cache"/chat-wallpaper-*.img >/dev/null 2>&1 && break
    sleep 0.5
  done
  sleep 4
  tr_shot "$tr_dir/themed.png"
  simctl terminate "$udid" "$bundle_id" >/dev/null 2>&1 || true
  note "- applied mocha-wallpaper; cache: appearance.json $(tr_digest), $(ls "$tr_cache" 2>/dev/null | tr '\n' ' ')"
  launches=()
  for i in $(seq -w 1 "$theme_relaunches"); do
    d="$tr_dir/launch-$i"
    mkdir -p "$d"
    before="$(tr_digest)"
    tr_launch
    # The first frames: as fast as simctl takes them (about 0.2-0.4 s each), for about 4 s.
    start=$SECONDS k=0
    while (( SECONDS - start < 4 && k < 20 )); do
      k=$((k + 1))
      tr_shot "$d/f$(printf '%02d' "$k").png"
    done
    sleep 3
    tr_shot "$d/settled.png"
    simctl terminate "$udid" "$bundle_id" >/dev/null 2>&1 || true
    note "- launch $i: cache before $before, after $(tr_digest), $k early frames"
    launches+=("$tr_small/launch-$i")
  done
  # Downscaled copies for the count (pure-Python decoding of full stills is slow).
  for f in "$tr_dir"/*.png "$tr_dir"/launch-*/*.png; do
    rel="${f#"$tr_dir"/}"
    mkdir -p "$tr_small/$(dirname "$rel")"
    sips -s format png --resampleHeightWidth 160 74 "$f" --out "$tr_small/$rel" >/dev/null 2>&1 || true
  done
  python3 -I scripts/ci/ios_theme_relaunch_count.py --stock "$tr_small/stock.png" --themed "$tr_small/themed.png" \
    --out "$tr_dir/verdict.json" "${launches[@]}" | tee -a "$summary" || note "- theme-relaunch: the count failed"
  note "- theme-relaunch: $((SECONDS - t0)) s"
fi

# --- What's New clip (clips) ----------------------------------------------
if [[ "$mode" == clips ]]; then
  t0=$SECONDS
  clip_status=0
  note ""
  note "## What's New clip: $clip_id"
  note ""
  for role in "${clip_roles[@]}"; do
    side_app="$app"
    [[ "$role" == after ]] || side_app="$base_app"
    if [[ -z "$side_app" ]]; then
      clip_status=1
      note "- $role: no clip: no app at ${listperf_base:-its commit} (see above)"
      continue
    fi
    if python3 -I scripts/cmux-next/media/whats-new-clips.py record-iphone "$clip_id" --simctl-set "$sims" \
        --udid "$udid" --bundle-id "$bundle_id" --app "$side_app" --out "$out/whats-new-clips/$role" \
        >"$work/clip-$role.log" 2>&1; then
      note "- $role: whats-new-clips/$role/ ($( [[ "$role" == after ]] && git rev-parse --short=12 HEAD || echo "${listperf_base:0:12}"))"
    else
      clip_status=1
      note "- $role: no clip: $(tail -n 1 "$work/clip-$role.log")"
    fi
  done
  if [[ -d "$out/whats-new-clips" ]]; then
    (cd "$out" && rm -f whats-new-clips.zip && zip -qr -1 -n .png:.mp4:.jpg:.jpeg:.zip:.gz whats-new-clips.zip whats-new-clips)
  fi
  note "- clips: $((SECONDS - t0)) s"
fi

# --- List frame rate (listperf) --------------------------------------------
if [[ "$mode" == listperf ]]; then
  t0=$SECONDS
  lp="$out/listperf"
  mkdir -p "$lp"
  sides=(head)
  [[ -z "$base_app" ]] || sides=(base head)
  note ""
  note "## List frame rate (ListStressRig, Demo build, ${device_type##*.} on ${runtime##*.})"
  note ""
  note "| Run | Window | Frames | p99 ms | Max ms | Hitch ms/s | Main CPU ms/s |"
  note "| --- | --- | --- | --- | --- | --- | --- |"
  for rep in $(seq 1 "$listperf_reps"); do
    for case_name in "${listperf_cases[@]}"; do
      line="$(printf '%s\n' "${listperf_table[@]}" | awk -v c="$case_name" '$1 == c')"
      read -r _label screen settings < <(printf '%s\n' "$line")
      for side in "${sides[@]}"; do
        run="$side-$case_name-r$rep"
        side_app="$app"
        [[ "$side" == head ]] || side_app="$base_app"
        envs=(SIMCTL_CHILD_CMUX_MOBILE_FRAMELOG=1 SIMCTL_CHILD_CMUX_MOBILE_MOCK_AUTH=1
          "SIMCTL_CHILD_CMUX_MOBILE_LIST_SCREEN=$screen" SIMCTL_CHILD_CMUX_MOBILE_LIST_EXIT_WHEN_DONE=1)
        coord_sim=0
        for kv in $settings; do
          if [[ "$kv" == LIST_EVENTS=coord-sim ]]; then coord_sim=1; continue; fi
          envs+=("SIMCTL_CHILD_CMUX_MOBILE_$kv")
        done
        # A clean install of this side's app: no data container carried over from the other side.
        simctl terminate "$udid" "$bundle_id" >/dev/null 2>&1 || true
        simctl uninstall "$udid" "$bundle_id" >/dev/null 2>&1 || true
        simctl install "$udid" "$side_app"
        if [[ "$coord_sim" == 1 ]]; then
          # One heavy coordinator's records from coord-sim (cmux-tui/crates/coord-sim, serde only: a few seconds to
          # build), written once, copied into this install's data container for CoordSimReplaySource.
          if [[ ! -s "$lp/coord-sim/coord-sim-chat.ndjson" ]]; then
            (cd cmux-tui/crates/coord-sim && cargo build --quiet --release) &&
              cmux-tui/crates/coord-sim/target/release/coord-sim surface --target ios --out "$lp/coord-sim" \
                --history "${COORD_SIM_HISTORY:-3000}" --rate "${COORD_SIM_RATE:-10}" --seconds 90 \
                --max-event-bytes 65536 >"$lp/coord-sim.txt" 2>&1 ||
              { echo "$run: coord-sim failed (see listperf/coord-sim.txt)"; listperf_status=1; }
          fi
          if [[ ! -s "$lp/coord-sim/coord-sim-chat.ndjson" ]]; then
            # No records: launching would measure an empty chat, so skip the run (listperf_status is already 1).
            echo "$run: skipped (no coord-sim records)"
            listperf_status=1
            continue
          fi
          events_dir="$(simctl get_app_container "$udid" "$bundle_id" data)/Library/Caches"
          mkdir -p "$events_dir"
          cp "$lp/coord-sim/coord-sim-chat.ndjson" "$events_dir/"
          history="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["history"])' \
            "$lp/coord-sim/coord-sim-chat.json" 2>/dev/null || echo 0)"
          envs+=("SIMCTL_CHILD_CMUX_MOBILE_LIST_EVENTS=$events_dir/coord-sim-chat.ndjson"
            "SIMCTL_CHILD_CMUX_MOBILE_LIST_EVENTS_HISTORY=$history")
        fi
        started=$SECONDS
        # The rig exits the app after its last pass; bounded at 300 s (rig.sh's WAIT).
        env "${envs[@]}" perl -e '$t=shift; defined($p=fork) or die qq(fork $!); if(!$p){setpgrp; exec @ARGV or die qq(exec $ARGV[0]: $!)} $SIG{$_}=sub{kill KILL=>-$p,$p; exit 142} for qw(ALRM INT TERM HUP); alarm $t; waitpid $p,0; exit($?&127 ? 128+($?&127) : $?>>8)' 300 xcrun simctl --set "$sims" launch --console-pty \
          --terminate-running-process "$udid" "$bundle_id" -cmuxMobile.setupComplete YES -cmux-mobile-no-restore \
          >"$lp/$run.console.txt" 2>&1 || { echo "$run: launch exited $? (142: the 300 s bound)"; listperf_status=1; }
        simctl terminate "$udid" "$bundle_id" >/dev/null 2>&1 || true
        caches="$(simctl get_app_container "$udid" "$bundle_id" data)/Library/Caches"
        cp "$caches/framelog.jsonl" "$lp/$run.jsonl" 2>/dev/null || : >"$lp/$run.jsonl"
        simctl spawn "$udid" log show --last "$(( SECONDS - started + 30 ))s" --style compact \
          --predicate 'subsystem == "dev.cmux.mobile" AND category == "frames"' 2>/dev/null |
          grep -E 'list-stress' | sed 's/^/# /' >>"$lp/$run.jsonl" || true
        python3 -I cmux-next-ios/verify/feedperf/summarize.py "$lp/$run.jsonl" >"$lp/$run.txt" 2>&1 || true
        echo "== $run ($(( SECONDS - started )) s)"
        grep -E 'POOLED|-open' "$lp/$run.txt" || { echo "$run: no windows"; listperf_status=1; }
        if [[ "$coord_sim" == 1 ]]; then
          grep -hoE "list-stress (coord-sim .*|memory .*)" "$lp/$run.jsonl" | sed "s/^/$run: /" | tee -a "$lp/coord-sim-summary.txt" || true
        fi
        python3 -I - "$lp/$run.txt" "$run" >>"$summary" <<'PY'
import sys
path, run = sys.argv[1], sys.argv[2]
rows = 0
for line in open(path):
    words = line.split()
    if not words or not (words[0] == "POOLED" or "-open" in words[0]):
        continue
    kv = dict(w.split("=", 1) for w in words if "=" in w)
    print(f"| {run} | {words[0]} | {kv.get('frames', '-')} | {kv.get('p99', '-')} | {kv.get('max', '-')} | "
          f"{kv.get('hitch_ms_per_s', '-')} | {kv.get('main_cpu_ms_per_s', '-')} |")
    rows += 1
if not rows:
    print(f"| {run} | no windows | | | | | |")
PY
      done
    done
  done
  simctl uninstall "$udid" "$bundle_id" >/dev/null 2>&1 || true
  note "- listperf: $((SECONDS - t0)) s; sides: ${sides[*]}; reps: $listperf_reps; logs: listperf/"
  if [[ -s "$lp/coord-sim-summary.txt" ]]; then
    while IFS= read -r coord_line; do note "- $coord_line"; done <"$lp/coord-sim-summary.txt"
  fi
  [[ "${listperf_status:-0}" -eq 0 ]] || note "- listperf: FAILED (a run did not finish or measured no windows; see listperf/)"
fi

# --- Battery and memory (energy) -------------------------------------------
if [[ "$mode" == energy ]]; then
  t0=$SECONDS
  en="$out/energy"
  mkdir -p "$en"
  sides=(head)
  label_ticks=()
  [[ -z "$base_app" ]] || sides=(base head)
  rusage=cmux-next-ios/verify/energy_rusage.py
  # Where a busy case's CPU goes: a 15 s CPU stack-sampling recording of the app right after its
  # sampled window (first rep, each side), summarized per main-thread symbol by
  # ios_sim_time_profile.py. The instrument, not the 'Time Profiler' template (its os_log source
  # never finishes saving on the fleet's hosts, as for `test profile`); attached to the app, else
  # every process (the summary groups by process). energy/profile-RUN/ keeps the summary and the trace.
  energy_time_profile() {
    local run=$1 pid=$2 d="$en/profile-$1" table bytes=0 gate
    if ! gate=$(bash scripts/ci/xctrace-kernel-ok.sh 2>&1); then
      echo "$run: no Time Profiler recording on this host ($gate); the energy counters above stand"
      return 0
    fi
    mkdir -p "$d"
    perl -e '$t=shift; defined($p=fork) or die qq(fork $!); if(!$p){setpgrp; exec @ARGV or die qq(exec $ARGV[0]: $!)} $SIG{$_}=sub{kill KILL=>-$p,$p; exit 142} for qw(ALRM INT TERM HUP); alarm $t; waitpid $p,0; exit($?&127 ? 128+($?&127) : $?>>8)' 600 xcrun xctrace record --instrument 'Time Profiler' --attach "$pid" \
      --time-limit 15s --output "$d/time.trace" --no-prompt >"$d/record.txt" 2>&1 ||
      echo "$run: xctrace Time Profiler --attach exited $?" >>"$d/record.txt"
    if [[ ! -d "$d/time.trace" ]]; then
      perl -e '$t=shift; defined($p=fork) or die qq(fork $!); if(!$p){setpgrp; exec @ARGV or die qq(exec $ARGV[0]: $!)} $SIG{$_}=sub{kill KILL=>-$p,$p; exit 142} for qw(ALRM INT TERM HUP); alarm $t; waitpid $p,0; exit($?&127 ? 128+($?&127) : $?>>8)' 600 xcrun xctrace record --instrument 'Time Profiler' --all-processes \
        --time-limit 15s --output "$d/time.trace" --no-prompt >>"$d/record.txt" 2>&1 ||
        echo "$run: xctrace Time Profiler --all-processes exited $?" >>"$d/record.txt"
    fi
    if [[ ! -d "$d/time.trace" ]]; then
      echo "$run: no Time Profiler trace (energy/profile-$run/record.txt): $(tail -n 1 "$d/record.txt" | cut -c1-200)"
      return 0
    fi
    table="$d/time-profile.xml"
    if perl -e '$t=shift; defined($p=fork) or die qq(fork $!); if(!$p){setpgrp; exec @ARGV or die qq(exec $ARGV[0]: $!)} $SIG{$_}=sub{kill KILL=>-$p,$p; exit 142} for qw(ALRM INT TERM HUP); alarm $t; waitpid $p,0; exit($?&127 ? 128+($?&127) : $?>>8)' 600 xcrun xctrace export --input "$d/time.trace" \
         --xpath '/trace-toc/run[@number="1"]/data/table[@schema="time-profile"]' --output "$table" >>"$d/record.txt" 2>&1 &&
       python3 -I scripts/ci/ios_sim_time_profile.py "$table" --markdown "$d/summary.md" --json "$d/summary.json" >"$d/brief.txt" 2>&1; then
      echo "== $run: Time Profiler, 15 s, main thread (energy/profile-$run/summary.md)"
      cat "$d/brief.txt"
      head -n 80 "$d/summary.md"
    else
      echo "$run: the Time Profiler trace exported no samples (energy/profile-$run/record.txt)"
    fi
    rm -f "$table"
    ditto -c -k --zlibCompressionLevel 1 --keepParent "$d/time.trace" "$d/time.trace.zip" 2>/dev/null || true
    rm -rf "$d/time.trace"
    if [[ -f "$d/time.trace.zip" ]]; then bytes=$(wc -c < "$d/time.trace.zip"); fi
    if (( bytes > 536870912 )); then rm -f "$d/time.trace.zip"; echo "$run: trace over 512 MiB zipped, dropped (the summary stays)"; fi
  }
  # The last `received-bytes total=N` the app logged (0 before the first).
  energy_received_total() {
    local n
    n="$(grep -oE 'FRAMELOG list-stress received-bytes total=[0-9]+' "$1" | tail -n 1 | sed 's/.*total=//')"
    echo "${n:-0}"
  }
  note ""
  note "## Battery and memory (Demo build, mock mode, ${device_type##*.} on ${runtime##*.}; cmux-next-ios/verify/energy.md)"
  note ""
  note "Kernel counters for the app's process (proc_pid_rusage, no root): CPU time, interrupt wakeups, ri_energy_nj as mW, phys_footprint."
  note ""
  note "| Run | Phase | s | CPU % | Wakeups/s | Energy mW | Received B/s | MEM start MB | MEM end MB | MEM max MB |"
  note "| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |"
  for rep in $(seq 1 "$energy_reps"); do
    for case_name in "${energy_cases[@]}"; do
      line="$(printf '%s\n' "${energy_table[@]}" | awk -v c="$case_name" '$1 == c')"
      read -r _label screen phase case_seconds settings < <(printf '%s\n' "$line")
      [[ "$case_seconds" != "-" ]] || case_seconds="$energy_seconds"
      # The rig's frames log says when its screen is ready: `holding SCREEN` once a still
      # (LIST_PASSES=0: idle, stream, background) has opened and settled, `list-stress SCREEN scroll=`
      # as the scroll case's passes begin. A loaded host takes longer, so the bench waits for the line.
      ready="FRAMELOG list-stress holding $screen"
      [[ "$phase" != scroll ]] || ready="FRAMELOG list-stress $screen scroll="
      for side in "${sides[@]}"; do
        run="$side-$case_name-r$rep"
        side_app="$app"
        [[ "$side" == head ]] || side_app="$base_app"
        envs=(SIMCTL_CHILD_CMUX_MOBILE_MOCK_AUTH=1 "SIMCTL_CHILD_CMUX_MOBILE_LIST_SCREEN=$screen")
        # @REPO@ is this checkout: a simulator app reads the host's files (the typical-hour session).
        for kv in $settings; do envs+=("SIMCTL_CHILD_CMUX_MOBILE_${kv//@REPO@/$PWD}"); done
        # A clean install of this side's app: no data container carried over from the other side.
        simctl terminate "$udid" "$bundle_id" >/dev/null 2>&1 || true
        simctl uninstall "$udid" "$bundle_id" >/dev/null 2>&1 || true
        simctl install "$udid" "$side_app"
        logf="$en/$run.frames.txt"
        simctl spawn "$udid" log stream --style compact --level default \
          --predicate 'subsystem == "dev.cmux.mobile" AND category == "frames"' >"$logf" 2>&1 &
        log_pid=$!
        sleep 2  # log stream attaches before the app starts
        # `simctl launch` prints "BUNDLE: PID"; the simulator's app is a process of this Mac.
        launched=$SECONDS
        pid="$(env "${envs[@]}" xcrun simctl --set "$sims" launch --terminate-running-process "$udid" "$bundle_id" \
          -cmuxMobile.setupComplete YES -cmux-mobile-no-restore | awk -F': ' '{ print $NF }' | tr -dc '0-9')"
        if [[ -z "$pid" ]]; then
          ( trap '' PIPE; echo "$run: no PID from simctl launch" ) || true; energy_status=1
          kill "$log_pid" 2>/dev/null || true; wait "$log_pid" 2>/dev/null || true
          continue
        fi
        until grep -qF -- "$ready" "$logf"; do
          (( SECONDS - launched < 180 )) || break
          sleep 1
        done
        if ! grep -qF -- "$ready" "$logf"; then
          ( trap '' PIPE; echo "$run: no '$ready' within 180 s of launch; not sampled" ) || true; energy_status=1
          kill "$log_pid" 2>/dev/null || true; wait "$log_pid" 2>/dev/null || true
          simctl terminate "$udid" "$bundle_id" >/dev/null 2>&1 || true
          continue
        fi
        echo "$run: ready $(( SECONDS - launched )) s after launch"
        if [[ "$phase" == background ]]; then
          simctl launch "$udid" com.apple.Preferences >/dev/null 2>&1 || { echo "$run: could not put Settings in front"; energy_status=1; }
          sleep 3
        fi
        # One kernel reading a second for case_seconds (energy_rusage.py); top beside it as a cross-check.
        top -l "$(( case_seconds + 1 ))" -s 1 -pid "$pid" -stats pid,cpu,idlew,power,mem >"$en/$run.top.txt" 2>&1 &
        top_pid=$!
        # A running chat (LIST_HOLD_TURN=1) logs each redraw of its elapsed time: count those in the sample.
        ticks_before="$(grep -cF -- "FRAMELOG list-stress label-tick" "$logf" || true)"
        # The bytes the app received (ReceivedByteCount.swift: the link's daemon channels, or the mock
        # shells' output in mock mode): its last logged total before and after the window.
        received_before="$(energy_received_total "$logf")"
        python3 -I "$rusage" sample "$pid" "$case_seconds" "$en/$run.rusage.jsonl" || echo "$run: rusage sampler exited $?"
        wait "$top_pid" 2>/dev/null || true
        sleep 1  # the counter logs its total a second after bytes arrive
        received_per_s=$(( ( $(energy_received_total "$logf") - received_before ) / case_seconds ))
        # An app without the counter (an older base) logs no total: `-`, not 0.
        grep -qF -- "FRAMELOG list-stress received-bytes" "$logf" || received_per_s=-
        if [[ " $settings " == *" LIST_HOLD_TURN=1 "* ]]; then
          ticks_after="$(grep -cF -- "FRAMELOG list-stress label-tick" "$logf" || true)"
          label_ticks+=("- $run: label ticks $(( ticks_after - ticks_before )) in $case_seconds s (elapsed-time redraws while sampled)")
        fi
        if [[ "$rep" == 1 && ( "$phase" == stream || "$phase" == scroll ) ]]; then energy_time_profile "$run" "$pid"; fi
        simctl terminate "$udid" "$bundle_id" >/dev/null 2>&1 || true
        simctl terminate "$udid" com.apple.Preferences >/dev/null 2>&1 || true
        kill "$log_pid" 2>/dev/null || true; wait "$log_pid" 2>/dev/null || true
        python3 -I cmux-next-ios/verify/energy_summary.py "$en/$run.rusage.jsonl" "$en/$run.top.txt" "$pid" "$run" "$phase" "$received_per_s" >"$en/$run.json" ||
          { echo "$run: no samples"; energy_status=1; continue; }
        python3 -I cmux-next-ios/verify/energy_summary.py --row "$en/$run.json" | tee -a "$summary"
      done
    done
  done
  simctl uninstall "$udid" "$bundle_id" >/dev/null 2>&1 || true
  for line in ${label_ticks[@]+"${label_ticks[@]}"}; do note "$line"; done
  note "- energy: $((SECONDS - t0)) s; sides: ${sides[*]}; reps: $energy_reps; samples: energy/"
  [[ "${energy_status:-0}" -eq 0 ]] || note "- energy: FAILED (a run had no PID, no ready line or no samples; see energy/)"
fi

# --- Mounted iOS Screen Sharing --------------------------------------------
if [[ "$mode" == screen-proof ]]; then
  python3 -I scripts/ci/cmux_next_screen_sharing_proof.py \
    --source-sha "$CMUX_SCREEN_PROOF_SOURCE" --mac-job "$CMUX_SCREEN_PROOF_MAC_JOB" \
    --artifact-sha256 "$CMUX_SCREEN_PROOF_ARTIFACT" --sims "$sims" --udid "$udid" \
    --viewer-name "$sim_name" --bundle-id "$bundle_id" --out "$out"
  # This proof publishes only its allowlisted receipt. Logs and screenshots
  # stay private; the ordinary simulator archive below must not package them.
  exit 0
fi

# --- Pairing by QR code ----------------------------------------------------
if [[ "$mode" == pair-e2e ]]; then
  t0=$SECONDS
  # mac_tag: this run's own tag, set before the phone build (the phone shares its build space).
  prev_last_log="$(cat /tmp/cmux-last-debug-log-path 2>/dev/null || true)"
  # The slot's kept one (picked with the tag, above), else this run's own, which goes at the end. The key goes before
  # the build and comes back only once it passed, so a build cut short is never reused (cleanup removes it).
  mac_dd="$work/mac-dd"
  if [[ -n "$mac_keep_tree" ]]; then mac_dd="$dd_root/mac-dd"; rm -f "$dd_root/mac-dd.key"; fi
  # A fleet step checks out no submodules (only their empty gitlink directories): the Mac app
  # needs Ghostty's headers, the ghostty-next tree and GhosttyKit.xcframework (a prebuilt
  # download), as the measure steps do (scripts/measure/action-signposts.sh). Without them
  # reload.sh stops at once: "ghostty/include/ghostty.h is missing" (step 4baf44ec, 2026-10-27).
  for sub in ghostty ghostty-next; do
    [[ -e "$sub/.git" ]] || git submodule update --init --depth 1 "$sub" >"$work/submodules.log" 2>&1 ||
      { tail -20 "$work/submodules.log"; echo "error: could not check out the $sub submodule" >&2; exit 1; }
  done
  if [[ ! -f GhosttyKit.xcframework/Info.plist ]]; then
    rm -rf GhosttyKit.xcframework
    if [[ -z "${GHOSTTYKIT_ARCHIVE_CACHE_DIR:-}" && -n "${CI_SHARED_CACHE_DIR:-}" ]]; then
      export GHOSTTYKIT_ARCHIVE_CACHE_DIR="$CI_SHARED_CACHE_DIR/ghosttykit-archives"
    fi
    ./scripts/download-prebuilt-ghosttykit.sh >"$work/ghosttykit.log" 2>&1 ||
      { tail -20 "$work/ghosttykit.log"; echo "error: could not download GhosttyKit.xcframework" >&2; exit 1; }
  fi
  # ghostty-vt-sys (ghostty-next) needs the fleet's pinned Zig 0.17 (the worker's tools, as
  # its probe reports); PATH can name /usr/local's 0.16, which it refuses ("Your Zig version
  # v0.16.0 does not meet the required build version of v0.17.0", steps
  # e00987962032845838c55ef5 and b9658de920bf40d484a998ac). Only ZIG, which ghostty-vt-sys
  # reads first: the classic Ghostty CLI helper reads CMUX_ZIG and needs its own 0.16, as
  # scripts/measure/projection.sh sets it.
  fleet_zig=/Users/Shared/cmux-build-fleet/tools/bin/zig
  vt_zig="${ZIG:-}"
  [[ -z "$vt_zig" && -x "$fleet_zig" ]] && vt_zig="$fleet_zig"
  # The Mac app compiles Metal shaders, and Xcode can ship without its separately
  # downloaded Metal Toolchain: reload.sh then fails late with "cannot execute tool
  # 'metal' due to missing Metal Toolchain" (step 476a7cbe, 2026-11-29). The script
  # is a no-op when the toolchain is there and downloads it for this Xcode otherwise.
  ./scripts/ensure-metal-toolchain.sh >"$work/metal-toolchain.log" 2>&1 ||
    { tail -20 "$work/metal-toolchain.log"; echo "error: the Metal Toolchain is missing and could not be downloaded" >&2; exit 1; }
  # A fleet build (CMUX_FLEET_BUILD_TAG) builds acpmux, optchat-chief and
  # cmux-mobile-host on a cache miss and requires them in the bundle.
  set +e
  ZIG="$vt_zig" CMUX_FLEET_BUILD_TAG="$mac_tag" ./scripts/reload.sh --tag "$mac_tag" --derived-data "$mac_dd" \
    --no-global-cli-links >"$work/mac-build.log" 2>&1
  status=$?
  # A reused DerivedData that fails (stale modules, a half-written index) builds once more from nothing.
  if [[ $status -ne 0 && "$mac_dd_how" == reuse ]]; then
    note "- Mac app: the kept DerivedData's build failed (exit $status); building it once more from nothing"
    mv "$work/mac-build.log" "$work/mac-build.reused.log"
    rm -rf "$mac_dd"
    mac_dd_how=fresh
    ZIG="$vt_zig" CMUX_FLEET_BUILD_TAG="$mac_tag" ./scripts/reload.sh --tag "$mac_tag" --derived-data "$mac_dd" \
      --no-global-cli-links >"$work/mac-build.log" 2>&1
    status=$?
  fi
  set -e
  cp "$work/mac-build.log" "$out/mac-build.log"
  mac_app="$mac_dd/Build/Products/Debug/cmux DEV $mac_tag.app"
  if [[ $status -ne 0 || ! -d "$mac_app" ]]; then
    # xcodebuild's failing step is often thousands of lines above its "BUILD FAILED" tail (run
    # 46162159864: the tail named only plug-in steps), and the log stays on the runner, so print
    # every compiler/tool error line first, then the tail.
    echo "== Mac app build errors (reload.sh exit $status):"
    grep -n -E '(^|[[:space:]:])(fatal )?error:|^error\[|Command .* failed with a nonzero exit code' "$work/mac-build.log" \
      | grep -v 'tagged cmux NEXT Mac app build failed' | head -80 || true
    echo "== last 60 lines:"
    tail -60 "$work/mac-build.log"
    echo "error: tagged cmux NEXT Mac app build failed" >&2
    exit 1
  fi
  mac_dd_say="DerivedData not kept (tracked changes over HEAD, or CMUX_IOS_PAIR_KEEP_MAC_DD=0)"
  if [[ -n "$mac_keep_tree" ]]; then
    python3 -I scripts/ci/ios_pair_mac_dd.py keep "$dd_root" "$mac_keep_tree" "$xcode_identity" "$mac_tag" \
      "$(git rev-parse HEAD)" || true
    mac_dd_say="the slot's kept DerivedData of tree ${mac_keep_tree:0:12}, reused"
    [[ "$mac_dd_how" == reuse ]] || mac_dd_say="a new DerivedData, kept for the next run of tree ${mac_keep_tree:0:12}"
  fi
  note "- Mac app: $((SECONDS - t0)) s (reload.sh --tag $mac_tag, Debug; $mac_dd_say)"
  set +e
  python3 -I scripts/ci/cmux_next_pair_e2e.py --mac-app "$mac_app" --ios-app "$app" --sims "$sims" \
    --udid "$udid" --bundle-id "$bundle_id" --work "$work" --out "$out" --summary "$summary" \
    ${pair_upload[@]+"${pair_upload[@]}"}
  pair_status=$?
  set -e
fi

# Cloud proof mode exports an allowlisted receipt only. The ordinary pair-e2e
# mode keeps its existing diagnostics and app artifact. This boundary runs
# after Python teardown, so a Python failure cannot leave raw Cloud captures in
# the public archive; a missing receipt makes the step fail.
if [[ -n "${CMUX_IOS_CLOUD_PROOF_FILE:-}" || "${CMUX_IOS_OWNER_ACCESS_PROOF:-0}" == 1 ]]; then
  python3 -I scripts/ci/cmux_next_cloud_pair_proof.py --export-out "$out" --status "${pair_status:-0}" || pair_status=1
  cat "$out/SUMMARY.md"
  [[ "${pair_status:-0}" -eq 0 ]] || pair_status=1
else
  # The app log goes through the pairing redactor: a pairing link or token it logged never reaches the artifact.
  if [[ $kit_only_run -eq 0 ]]; then
    if [[ "${app_log_captured:-0}" -eq 0 ]]; then
      simctl spawn "$udid" log show --last 10m --style compact --predicate 'process == "CmuxMobileApp"' 2>/dev/null |
        python3 -I scripts/ci/cmux_next_pair_e2e.py --redact > "$out/app-log.txt" || true
    fi
    cp "$work/build.log" "$out/build.log" 2>/dev/null || true
    # The app (so the same build runs on another Mac's simulator) and the recordings.
    if [[ -n "${app_zip_pid:-}" ]]; then
      wait "$app_zip_pid"
      app_zip_pid=""
    elif [[ -z "$ui_products_job" && "$ui_slim" != 1 ]]; then
      ditto -c -k --zlibCompressionLevel 1 --keepParent "$app" "$out/CmuxMobileApp-$configuration-simulator.app.zip"
    fi
  fi
  if [[ "$mode" == handoff ]]; then
    ditto -c -k --zlibCompressionLevel 1 --keepParent "$device_app" "$out/CmuxMobileApp-Demo-device-unsigned.app.zip"
    python3 -I cmux-next-ios/scripts/handoff_receipt.py manifest "$out/handoff.json" --tag "$handoff_tag" \
      --sha "$(git rev-parse HEAD)" --bundle-id "$bundle_id" --host "$(hostname -s)" \
      --simulator "${device_type##*.} on ${runtime##*.}" --sim-status "$handoff_sim_status" --sim-reason "$handoff_sim_reason"
  fi
  if [[ -d "$work/corpus" ]]; then
    mkdir -p "$out/corpus"
    cp "$work/corpus/"*.typescript "$work/corpus/"*.rate "$out/corpus/" 2>/dev/null || true
  fi
  pack_evidence_zip
fi
if [[ -z "${CMUX_IOS_CLOUD_PROOF_FILE:-}" && "${CMUX_IOS_OWNER_ACCESS_PROOF:-0}" != 1 ]]; then
  cat "$summary"
fi
if [[ "${test_status:-0}" -ne 0 ]]; then exit "$test_status"; fi
if [[ "${ui_status:-0}" -ne 0 ]]; then exit "$ui_status"; fi
if [[ "${profile_status:-0}" -ne 0 ]]; then exit "$profile_status"; fi
if [[ "${pair_status:-0}" -ne 0 ]]; then exit "$pair_status"; fi
if [[ "${listperf_status:-0}" -ne 0 ]]; then exit "$listperf_status"; fi
if [[ "${energy_status:-0}" -ne 0 ]]; then exit "$energy_status"; fi
if [[ "${clip_status:-0}" -ne 0 ]]; then exit "$clip_status"; fi
if [[ "${parity_status:-0}" -ne 0 ]]; then exit "$parity_status"; fi

if [[ "${perf_status:-0}" -ne 0 ]]; then exit "$perf_status"; fi

