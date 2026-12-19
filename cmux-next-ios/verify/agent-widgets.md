# Agent Widgets

Home Screen and Lock Screen widgets an agent writes from the person's description: "show my
running agents", "PR status board", "a retro scoreboard for my wins and losses".

## How it works

1. **Describe.** Settings > Widgets (`cmux://widgets`, `-cmux-mobile-settings-page widgets`) has a
   field, suggestions and five starters. The creation chat (`AgentWidgetStudioScreen`) sends the
   request with the authoring guide (`WidgetAuthoringGuide.prompt`: the API, the components, the
   rules, an example) to Chief: the Mac's Chief when it is connected, else Cloud Chief
   (`AgentWidgetsBridge.refreshAuthor`). Mock mode uses `DemoWidgetAuthor`.
2. **Check.** The reply's last ```js block is the script. The app runs it at all six sizes against
   the current data; a failure goes back to the agent once with the error. The previews draw the
   draft at real size (Small, Medium, Large, Lock Screen), and its controls work in place. Follow-ups
   edit the draft; Add saves it.
3. **Refresh.** The widget extension (`cmux-next-ios/Widgets`, `CmuxMobileWidgetExtension`) has one
   configurable widget, "Agent Widget". Editing it on the Home or Lock Screen picks which saved widget it
   shows. Each timeline entry runs the script in JavaScriptCore on the phone and draws the tree it returns.
4. **Controls.** `ui.button` and `ui.toggle` become `Button(intent: RunAgentWidgetActionIntent)`: a tap
   runs the script's `onAction` in the extension, keeps the state it returns, and WidgetKit redraws.
5. **Fresh content.** `cmux.ask(prompt)` returns the agent's last answer for that prompt and records it
   as pending when stale. The app answers pending prompts when it comes to the foreground or saves a
   widget (`AgentWidgetsBridge.answerPendingAsks`), then reloads the widgets.

## The sandbox

- A fresh `JSContext` per run with only the language built-ins, the prelude (`WidgetPrelude`: the `ui`
  builders and the `cmux` read API, plain JavaScript) and two JSON strings: the data snapshot and the
  widget's state. **No native function is bridged in**: no network, files, timers, app calls or
  `fetch`/`XMLHttpRequest` (the test `theScriptSeesNoNativeFunctions` checks the globals).
- What comes back is JSON, decoded into `WidgetNode`. The renderer draws a fixed component list
  (`WidgetComponent`); unknown types are dropped. Links open only `cmux*://` and `https://`.
- Limits (`WidgetLimits`): 64 KB of source, 240 components, 14 levels, 600-character strings,
  16 KB of state, 4 asks per render, 1.5 s per run. JavaScriptCore has no public way to stop a
  running script, so a run past its deadline is abandoned on its thread, reported, and the widget
  is disabled (`disabledReason`) until it is edited. Every saved script has passed one run at every
  size in the app first.

## Data the widgets read

`CmuxWidgetSnapshot`, written by the app (`AgentWidgetsBridge`) about 1.5 s after its lists settle and
whenever it goes to the background: Macs, workspaces (name, Mac, branch, unread, agent count), agents
(each agent tab's title, harness, working/waiting/idle, workspace, Mac; Chief's last message),
notifications (the Feed's open items) and the agents' answers to `cmux.ask`. The app does not have PR
data yet, so `cmux.pullRequests()` is empty on a live phone and the PR board starter asks an agent
for its branches' PRs as JSON.

## Storage without an App Group

Device builds are signed without an App Group (project.yml `CMUX_MOBILE_APP_GROUP`), so the app and the
extension share through the Keychain group the notification extensions already use
(`$(DEVELOPMENT_TEAM).<bundle>.push`, `KeychainWidgetBlobStore`, service `dev.cmux.mobile.widgets`),
readable after first unlock on this device only.

## Builds

- Debug, Demo, Release and Production embed the extension (`<bundle>.widgets`; the team wildcard
  profile signs it, `scripts/sign_device_app.py`).
- TestFlight, TestFlightStaging, AppStore and Beta have no distribution profile for `.widgets` yet:
  `CMUX_MOBILE_WIDGETS=NO` builds the extension unsigned and the app's "Agent Widgets" phase removes it
  before signing, so those apps carry the same two extensions as before (`testflight-build.sh` checks
  that list). Shipping it there needs the App ID and profiles, then `CMUX_MOBILE_WIDGETS: "YES"`.

## Screenshots and demos (DEBUG)

`-cmux-mobile-settings-page widgets` plus `WidgetDebugLaunch`'s arguments: `-cmux-mobile-widgets-seed YES`,
`-cmux-mobile-widgets-matrix STARTER` (`-cmux-mobile-widgets-matrix-part lock`,
`-cmux-mobile-widgets-matrix-data empty`), `-cmux-mobile-widgets-studio TEXT`, `-cmux-mobile-widgets-demo YES`.
With `CMUX_MOBILE_MOCK_AUTH=1` the data is `CmuxWidgetSnapshot.sample()` and Chief is `DemoWidgetAuthor`.

## Tests

`CmuxMobileKit/Tests/CmuxMobileWidgetsTests`: every starter at every size with data and without, the
sandbox's globals, the deadline and disabling, errors, limits, unknown components, actions and state,
asks, reply parsing and the store.

## Not yet

- Asks go through Chief's own conversation; a hidden thread for them would keep Chief's chat clean.
- The Mac does not send PR state to the phone; a `pullRequest` per workspace would make the PR board
  live without an agent.
- The component list overlaps the app runtime's scene format (`cmux-tui/crates/cmux-app-host/js/ABI.md`,
  "Scene ops"); one shared vocabulary would let Mac panes, chat cards and these widgets share a renderer.
