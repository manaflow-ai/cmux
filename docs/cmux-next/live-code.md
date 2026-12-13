# Live code: change your own app's Swift while it runs

Labs > **Live Code** (`labs.liveCode`) is an opt-in, temporary switch. Turn it on in a live code build
and the Swift you edit in your own checkout applies to the running app in seconds, with no new build
and no relaunch. Turn it off and the next launch is the app as built. Nobody who leaves it off pays
anything: the shipped app is never built for live code, and only Debug and bench builds watch at all
until a patch's signer is checked (cmux#13742).

A live code build is slower than the regular build of the same tag the whole time it runs, whether
the switch is on or off (see [How it works](#how-it-works)). So for hot-building, switch the build,
not just the setting: `scripts/live-code/switch.sh on TAG` before you start, and
`scripts/live-code/switch.sh off TAG` when you're done. The two builds stay side by side, each in its
own DerivedData, so each switch compiles only what changed since that build was last used.

| You want | Do this |
|---|---|
| Switch a tag to its live code build, Live Code on | `scripts/live-code/switch.sh on mine` (builds it the first time, in `~/Library/Caches/cmux-next/live-code-builds/mine`) |
| Switch back to the regular build, Live Code off | `scripts/live-code/switch.sh off mine` |
| Which build and setting a tag has | `scripts/live-code/switch.sh status mine` |
| Live mode on, in a tagged build: a restart into the live code build (built once per commit), sessions kept, your edits patched in, then every save | `cmux live start --swift`, Cmd-Shift-P > **Start Swift Live Mode**, or the button at the end of Settings > Advanced |
| Live mode off: a restart into the optimized build of your edited checkout (made in the background while you edit), sessions kept | `cmux live stop --swift`, or **Stop Swift Live Mode**; `--discard` restarts into the build from before live mode |
| Is it on | `cmux live status` (its Swift line); the window's top row shows **Live mode** |
| Apply an edit by hand in live mode (saves already apply) | `scripts/live-code/live-mode.py patch FILE.swift` (patch.py with the live build's log and folder) |
| A live code build of your checkout (once) | `scripts/live-code/build.sh ~/live-code-build mine` (Debug; add `bench` after the tag for the bench configuration) |
| Turn it on | Settings > Advanced > Labs > Live Code, or `cmux settings set labs.liveCode true`, then relaunch |
| Apply your edits | `scripts/live-code/patch.py --log ~/live-code-build/xcodebuild.log --live ~/Library/Caches/cmux-next/live-code FILE.swift` (each file compiles with its own module's command) |
| Hot optimize: make the build you edited fast, no rebuild or relaunch | `scripts/live-code/patch.py --log ~/live-code-build/xcodebuild.log --module CmuxNextApp --live ~/Library/Caches/cmux-next/live-code --optimize --all` ([below](#hot-optimize)) |
| See what is applied | `cmux live-code status` (each patch newest first: commit, files, functions; the last error) |
| Apply a built patch | `cmux live-code apply PATCH.dylib` (waits for the app's answer) |
| Undo the newest patch | `cmux live-code undo` (`--all`: back to the code as built) |
| Read the app's live code log | `cmux live-code log` |
| Back to normal | `scripts/live-code/switch.sh off TAG`. Live Code off alone stops the watching, but the slower build keeps running |
| Try a pull request's Swift in a copy | `scripts/cmux-next/try-pr.sh <PR> --from <the build>.app --live-code <the reload's log>` ([hot-reload.md](hot-reload.md#try-a-pull-request-without-knowing-what-it-changed)) |

`CMUX_LIVE_CODE_DIR=DIR` starts the same watcher on another folder with no switch (the fleet's
measurement, `scripts/measure/live-code-app.sh`, does this).

What the live code build costs while it runs, against a regular build of the same commit:
`scripts/measure/live-code-cost.sh` on a fleet Mac (build seconds, binary and app size, and the
instant-create bench of both apps interleaved, compared with `scripts/measure/bench-ab/bench_ab.py`).

## On by default in DEV

Leo (2026-12-08): "what even causes us to need to rebuild the whole app JUST for swift/its ui anyways.
shouldn't there be ways to just... not?" So a tagged Debug build is the live code build, and it is live
from its first launch: save a Swift file of any CmuxNext module and the running app shows it, with no
build, no relaunch, and every window, route and view state where it was.

- `./scripts/reload.sh --tag T --launch` builds the live code build (`CMUX_LIVE_CODE_BUILD=1`: CmuxNext a
  file at a time, linked so its functions can be repointed). Debug is `-Onone` already, so the app runs as
  fast as the plain Debug build. It links a second time only when the set of CmuxNext symbols changed
  since the tag's last build (the list's name carries its contents, so Xcode sees a new flag and relinks).
- After the launch, `live-mode.py adopt` makes that app the tag's live build and starts the watcher:
  each save patches in (phases in `~/Library/Caches/cmux-next/live-mode/T/phases.jsonl`). The tag has its
  own live folder (`CMUX_LIVE_CODE_DIR` in the app's Info.plist,
  `~/Library/Caches/cmux-next/live-mode/T/dev/live-code`), so two tagged apps never load each other's
  patches. Labs > Live Code need not be on.
- Each build keeps every CmuxNext module's latest compile command in
  `~/Library/Caches/cmux-next/live-mode/T/dev/build/xcodebuild.log` (`live-mode.py merge-log`): an
  incremental build logs only what it compiled, and `patch.py` needs a command for each module.
- `cmux live stop --swift` ends the watcher; the app keeps running. `cmux live start --swift` on an app
  built this way watches it again, with no build or restart. A save that cannot patch in (below) waits
  for the next `reload.sh`.
- `--no-live-code` (or `CMUX_LIVE_CODE_BUILD=0`) builds the plain Debug build. Release, bench and
  NIGHTLY builds are never live code builds by default.
- Each save that reaches the app appends `{"at", "seconds"}` (save to applied) to
  `ui-edit-to-see.jsonl` under `$CMUX_SPEED_CHAIN_DIR`.

## SwiftUI views

SwiftUI calls a view's `body` again only when something the view depends on changed, so a patched body
would wait for the next unrelated change. Every SwiftUI view in CmuxNext starts its body with
`let _ = LiveCodeTick.observe()` (CmuxNextCompat): the body depends on `LiveCodeTick` (Observation, so no
new SwiftUI import), which moves once per patch applied or undone, so the body runs again with the new
code and its `@State`, focus and scroll position stay. A new view needs the same line. `scripts/measure/live-code-swiftui-probe.sh` shows why this
and not the alternatives: invalidating the hosting view runs no body, an environment value at the root
reaches only views that read it, and a new identity at the root (the iPhone app's redraw) runs every body
but loses every `@State`. In a build that does not watch, `observe()` reads nothing.

AppKit views draw, lay out and update their layers again after every patch, and every theme hook runs
too (`ThemeStore.repaintAll`): colors, fonts and metrics set in `viewDidChangeEffectiveAppearance` or
`themeDidChange` take the new code. What a view sets up once (in `init` or when it moves to a window)
runs again only when the view is made again.

## How it works

- **The build** (`scripts/live-code/build.sh`), in two passes. The first, `CMUX_LIVE_CODE_BUILD=1`,
  compiles every CmuxNext module (all link into the one app executable) unoptimized, testable and a
  file at a time, and links the app with classic binds and its symbols exported. Third-party packages
  keep the configuration's optimization. The second links it again with the Swift symbols in its export
  trie that name a CmuxNext module made
  interposable (`CMUX_LIVE_CODE_INTERPOSABLE_LIST`), so the app's calls to its own functions go
  through pointers dyld can repoint. The first pass alone builds an app no patch can repoint, and a
  blanket `-interposable` stops the app at launch (a private type's symbol dyld cannot bind). The
  first pass's log, `xcodebuild.log`, is the one `patch.py` reads. That costs some speed and size,
  which is why only this build has it: every call between the CmuxNext modules' functions goes
  through a pointer and is never inlined, and nothing is stripped as unused. `build.sh` writes the
  build's size and symbol counts to `cost.json`. `switch.sh` builds into its own DerivedData
  (`CMUX_DERIVED_DATA`), so the tag's regular build is never overwritten.
- **The patch.** `patch.py` compiles each edited file with the frontend command the build logged for
  its module (its folder under `Sources/`), links their objects into a dylib, signs it and moves it
  into the live folder. It signs ad hoc unless `--sign IDENTITY` (or `CMUX_LIVE_CODE_SIGN_IDENTITY`)
  names a codesign identity: a Debug or bench build loads an ad hoc patch, any other build signed by
  a team only one signed by that team, so a Release live code build signed by a team refuses an ad
  hoc patch.
- **The app** (`CmuxNextLiveCode`). It loads each new patch once and refuses it when a type changed
  size (a stored property added or removed). It repoints every function the patch defines, then
  invalidates and draws every window. A new `*.rollback` file in the folder undoes the newest patch:
  every function it replaced runs the code before it again, and every window redraws. Each line it
  applies, rolls back or refuses goes to `live-code.log` in the folder.

## Repairing a running app

`cmux live-code` (the app's own bundled `cmux`) and its MCP tools (`live_code_status`,
`live_code_apply`, `live_code_undo`, `live_code_log`, for an agent in an acpmux session or any
harness) work through the live folder, never the app's window or its main thread. A patch that
wedged the UI can still be undone: the app's engine is an actor off the main thread, and only the
redraw waits for the main thread. `status` exits 3 when no app watches the folder, its last status still shown. When the app does not answer at all (exit 4, or the tools'
`live_code.no_answer`), relaunch it: the next launch runs the code as built. Outside Debug and bench,
an app signed by a team loads only a patch signed by that team (cmux#13742), and `status` says so
as `team_signed_only`. It loads one only while macOS enforces library validation on it (the hardened
runtime, without the disable-library-validation entitlement), so the file dyld maps is checked too,
not just the copy the app checked; without it, every patch is refused and the log says why. An app with no team (unsigned or ad hoc, so never notarized or distributed)
loads any validly signed patch, ad hoc included, and its log says so when it starts watching.
Whether the app has a team comes from its own running code signature only. `--dir` (or `CMUX_LIVE_CODE_DIR`) names another live folder.

The folder's protocol, for tools of their own: a new `NAME.dylib` applies (with `NAME.json`, its
commit and files, written first); a new `*.rollback` undoes the newest patch and a new
`*.rollback-all` undoes them all; the app answers each by name in `live-code.log` (`applied NAME`,
`rolled back NAME`, `NAME refused: why`) and keeps `status.json`. Write a file under a hidden name
and rename it into place.

## Hot optimize

A live code build runs `CmuxNextApp` at `-Onone`. `--optimize --all` compiles every file of the
module again at `-O`, your edits on disk included, against the running build, and applies the
result as one patch: the app you live edited keeps running, now on optimized code. It is the same
patch path as an edit, so it shows in `live-code.log` and one `*.rollback` undoes it.

- It leaves out each file that defines a stored global or static (`static let`, `static var`, a
  file-level `let` or `var`). A patch would bring its own empty copy of that state, and the app's
  would be lost. Those files keep the code they run now.
- What stays slower than a regular build: calls between the app's own functions still go through a
  pointer, so the optimizer inlines only within a file, and the other modules are as built.
- The patch's last line says how many files it optimized (`files=`), how many it left out
  (`kept_for_state=`) and how long the compile took. The compiles run in parallel (`--jobs`,
  default: every core).

## What applies, and what needs a rebuild

Applies: changes inside functions and computed properties of any CmuxNext module, AppKit drawing,
layout and theme hook code, and SwiftUI bodies (above), which run again at once. Needs a rebuild: stored properties, enum cases, protocols,
resources, strings and `Package.swift`. leo-workspace `research/2026-11-04-hot-swap-architecture.md`
has the numbers and what would make more of them live.

A SwiftUI `body` applies when its view type stays the same: values, strings, colors, conditions and
the code it calls. A view or modifier added to or removed from a `body` changes its `some View`
type, which the build's conformance names, so the app refuses that patch and says so in its log
(`a some View ... result's type changed`) instead of reading the new body as the old type.

## Live mode: restart into the live code build and back

Leo (2026-11-05): "So caveat (for now?) is that toggling it on will slow things because the
functions become more… loose? But there should likely be a way to switch it on and off for when
you're hot-building". The live code build is slower and bigger than the normal one (CmuxNextApp
unoptimized, a file at a time, its calls interposable), and that cost is in how the app is built.
So live mode swaps builds instead of flipping a setting:

Leo then: "For the swift bit why can't we simply apply after switching the build?" So it is one flow:

- **Start** (`cmux live start --swift`, `scripts/live-code/live-mode.py start`). The first time for the
  checkout's HEAD it builds the live code build with `build.sh`, build-only
  (`reload.sh --build-only --keep-app`), while the app keeps running, and records the Swift it
  compiled. It turns Labs > Live Code on (from a terminal that is the user-only confirmation sheet in
  cmux; the app's own button is the person's click), quits the app keeping every session (SIGTERM,
  as `reload.sh`), renames the running bundle aside and the live one into its place, and starts it
  with the tag's own launchd job. Then every CmuxNextApp file that differs from what the live build
  compiled is patched in at once: your edits are in right away.
- **A new commit, no build.** Leo (2026-11-05): "do you need it to be a build versus do you need
  actually just to be able to test out that change on its own ... We can just reuse an existing copy
  ... propagating from the previous change". After a pull or a commit, start reuses the tag's last
  live code build when everything that differs from what it compiled patches in (only existing
  CmuxNextApp files changed): it restarts into that build and patches the difference in, with no
  build, as the watcher already does for a pull while live mode is on. Status and the start line say
  `the live code build of OLD, patched up to NEW`. Any other change since that build (a new or
  deleted file, another module or shared package, a resource, `webviews/`, a manifest, an untracked
  file; git decides) builds HEAD as before; so does `--fresh` (`cmux live start --swift --fresh`). A difference the
  app refuses (a type's layout changed) waits for the stop build, and the start line names `--fresh`.
- **While on**, a watcher (`live-mode.py watch`, in the background) patches each saved CmuxNextApp
  file in, and once saves stop for 20 s it makes the optimized build of the edited checkout
  (`reload.sh --tag TAG --build-only`, the tag's own warm derived data, at background priority).
  It stops when live mode does. It hears a save by FSEvents (no poll; only the saved files are read
  again) and patch.py reads the build's compile command from `xcodebuild.log` once, into
  `xcodebuild.log.commands.json`, which the watcher fills when it starts. Each save's phases (saved,
  heard, lookup, compile, link, placed, applied by the app) are one line in the tag's
  `~/Library/Caches/cmux-next/live-mode/TAG/phases.jsonl`.
- **Stop** restarts into that optimized build, so the edits are kept and fast. If saves came after
  it, stop builds the rest first (incremental). `--discard` restarts into the build that ran before
  live mode instead; your files are not touched.
- Both print the restart time (quit to the app answering with its layout loaded) and whether every
  workspace, tab and running terminal is still there. A launch that fails puts the old build back
  and starts it.
- **Edits that can't apply live** wait for the stop build, and `cmux live status` counts them: a
  stored property or any other change of a type's layout (the app refuses that patch and says so),
  a file of another module, a new file, a deleted file. The function bodies, computed properties
  and methods of existing CmuxNextApp files apply.
- The cache is `~/Library/Caches/cmux-next/live-mode/<tag>/`: per commit, `build/` (its
  `xcodebuild.log` is what patches compile with), the Swift it compiled and `live.app` while it is
  not installed; `before.app`, the build that ran before live mode; `edited.app`, the optimized
  build of the edited checkout. The next start of the same commit, or of a later one whose
  difference patches in, is a restart and a patch, no build. A swap is two renames on one volume.
- The "Live mode" mark shows only in a live code build (its Info.plist has `CMUXLiveCodeBuild`): a
  normal build with Labs > Live Code on watches the folder but cannot be patched.

The builds run on the Mac that runs the app, because a patch is compiled with the live build's own
intermediates (`patch.py` reads its `xcodebuild.log`), and the stop build is the incremental build
of that checkout: a build fetched from another Mac could not take patches. On a fleet Mac that is
the fleet's build. The fleet run is `scripts/measure/live-mode-swift.sh`: an edit before start,
a save while on, and a stop into the optimized build, counted in pixels.

Measured on a fleet Mac after cmux#54531 (FSEvents watch, cached compile command): pending,
RFD 0174 slice 6.

## What a NIGHTLY can and can't do

- Can: cmux Live for the web UI (`cmux live start`), and a pull request's Swift in a copy
  (`scripts/cmux-next/try-pr.sh <PR> --live-code <log>`).
- Can: a commit's Swift, optimized, in a copy of the NIGHTLY that stays on disk and launches cold, with no
  dev build: `scripts/cmux-next/swap-binary.sh build <sha> OUT` on a fleet Mac (the app's executable and its
  packages' resource bundles, built Release as the nightly builds them), then
  `scripts/cmux-next/side-instance.sh make NAME --from "/Applications/cmux NIGHTLY.app" --swap OUT`.
  Remove the copy to take the change out. `swap-binary.sh check <nightly commit> <sha>` says whether the
  commit's diff is one a swap carries (not Info.plist, entitlements, the project, helpers or web bundles).
  Launch A/Bs use it as `scripts/measure/launch-ready.sh dmg=swap`.
- Can't: live mode. `cmux live start --swift` refuses a NIGHTLY, and so do the palette and Settings
  buttons: no live code build of its commit is built or signed for it to restart into, and a
  Release build may load only patches signed by the app's own team (cmux#13742), which a person's
  checkout cannot make. Unsigned, ad hoc patches stay Debug and bench only.

## The iPhone app in the iOS Simulator

Leo (2026-11-17): "can you just put the projection of whatever I have on Cosmic Gray just
as like a constantly running thing, and then you guys can just keep testing that as you go, just
like hot swapping or whatever, similar to like how you can do stuff with [a JavaScript hot-reload tool]."

The iPhone app (cmux-next-ios) takes the same patches in the iOS Simulator: a simulator app is a
macOS process, so it loads an ad hoc signed dylib from a folder on the Mac's disk, and its engine
is this one (Packages/Shared/CmuxLiveCode). `scripts/live-code/ios-sim.sh` is the whole loop:

| You want | Do this |
|---|---|
| The live code build, once (Demo, or Debug) | `scripts/live-code/ios-sim.sh build OUT` |
| Run it on a booted simulator, watching `OUT/live` | `scripts/live-code/ios-sim.sh run OUT UDID [KEY=VALUE...]` |
| Apply edited files (the app or CmuxMobileKit) | `scripts/live-code/ios-sim.sh patch OUT FILE.swift...` |
| Undo the newest patch (or all) | `scripts/live-code/ios-sim.sh undo OUT [--all]` |
| The app's log | `scripts/live-code/ios-sim.sh log OUT` |

`IOS_SIM_SET` names a simctl device set. The build is the macOS app's two passes on the app target
and every CmuxMobileKit module, plus `-enable-private-imports`: most of the app's views are
`private struct`s, whose functions are otherwise local to their file and could never be repointed.
Only a DEBUG configuration is built this way, and only the app's DEBUG code starts the watcher
(`LiveCodeRedraw`), so Release, TestFlight and App Store builds are as before. On iOS the engine's
sources compile only with DEBUG, so a Release binary holds no `CmuxLiveCode` symbol, no loader and
no private dyld symbol name, though `project.yml` links the package into every configuration.

The redraw: SwiftUI calls a `body` again only when something it read changed, so after each patch
the app's root (`liveCodeRedraw(_:)`) takes a new identity and SwiftUI builds the whole tree again
with the new code. State below the root starts over, as after a relaunch; the process, its
connections and models stay. dyld_dynamic_interpose is there in the simulator's dyld (the app logs
it when it starts watching); without it the rebind of the app's symbol pointers alone repoints.

What it costs and saves, measured by `scripts/measure/ios-live-code.py` (an edit saved to the
edit's color in the simulator's screenshot) on a fleet Mac:

| Edit saved -> visible (6 edits, iPhone 17 Pro, iOS 26.5) | p50 | min | max |
|---|---|---|---|
| `ios-sim.sh patch` (patch.py compiles the file; load and repoint 40-62 ms) | 1.9 s | 1.5 s | 2.2 s |
| warm incremental xcodebuild + `simctl install` + relaunch | 15.9 s | 13.1 s | 23.2 s |

The live code build itself takes about 2.5 minutes from an empty DerivedData (both passes, `-jobs 6`).
The app it makes is 190 MB and exports 79,324 interposable symbols.

## The iPhone app on a device: cmux Dev

The same patches reach a real iPhone (cmuxterm-hq `docs/design/ios-dev-channels.md`, step 4): "Hot
Swift on the device: #45397's engine targeting `iphoneos`, patches signed by the Mac, sent over the
link, loaded by cmux Dev only." A phone cannot read a folder on the Mac, so the patch travels on the
link: `patch.py` compiles an arm64 iphoneos patch and signs it with the identity that signed the
app (this Mac's Apple Development certificate, team 7WLXT3NR37), the Mac's cmux NEXT host streams
it on the `live-code` service (cmux-next-ios/PROTOCOL.md), and cmux Dev writes it into its own
live folder, where the engine checks it and loads it.

| You want | Do this, on the Mac the phone is attached to and linked with |
|---|---|
| The live code build of cmux Dev, once | `scripts/live-code/ios-device.sh build OUT` |
| Sign, install and launch it on the phone | `scripts/live-code/ios-device.sh run OUT UDID` |
| Apply edited files | `scripts/live-code/ios-device.sh patch OUT FILE.swift...` |
| Undo the newest patch (or all) | `scripts/live-code/ios-device.sh undo OUT [--all]` |
| The log (the host's lines and the phone's) | `scripts/live-code/ios-device.sh log` |

Who may load what: only a DEBUG build has the engine on iOS; only cmux Dev or a tagged dev build
(`dev.cmux.mobile.*`) launched with `CMUX_LIVE_CODE_LINK=1` (`run` passes it) opens the service;
and the engine loads only a patch whose code signature names the app's own team and is not ad hoc
(`DevicePatchSignature.swift` reads both Mach-O signatures; iOS has no SecStaticCode). The kernel
checks the same again when it maps the code: a third-party iOS app always has library validation.
`patch.py` refuses an ad hoc patch for a device target. `check-production-binary.sh` fails a
Release, TestFlight or App Store build that holds any of the live code strings.
