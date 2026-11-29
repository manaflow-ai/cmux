# cmux NEXT toasts: every one, and whether a person can act on it

Leo, 2026-11-28: "i just dont think toasts all the time popping up is really that useful/interesting/actionable. and
it's also kinda ugly and non parseable"

This is the inventory (part 1 of lane `next-toast-quiet`, ask-14f85d26a1). It lists each place NEXT raises a toast,
what triggers it, the words, and whether a person can do something about it. The cut, coalesce and Rust parts work
from this list. Read at `feat-cmux-next` e1aae2248ec (2026-11-29).

## How a toast is drawn

- One center draws every native toast: `CmuxToastCenter.show`
  (`Packages/macOS/CmuxNext/Sources/CmuxNextDesign/Toast/CmuxToastCenter.swift:118`).
- Since #65911, a toast whose `cause` is `.background` and that has no real action never draws. It becomes one JSON
  line in os_log (subsystem `com.cmuxterm.app.next`, category `toast`) and is kept in `notices`, which
  `cmux debug toast` lists.
- An untagged toast takes its cause from `causeOfUntagged`. `AppDelegate.swift:406` makes that `.person` while a
  person's action runs (`ActionRunScope.isPersonsAction()`), else `.background`.
- The agent pane's webview toasts (`paneNotices.transient/failed/senderMissing`, `webviews/src/agent-session/acpmux/paneToasts.ts`)
  go to the native host as `pane.toast` (`cmux-agent-pane-policy/src/page_request.rs:396` → `AgentPaneModel+Header.swift:296`).
  They are untagged and have no buttons. The page draws its own stack only with no host, or for toasts that need
  buttons (settle Undo, share).
- Rust crates do not raise toasts. They decide whether one shows and with what words (closed-tab undo, window close,
  cloud move landed), and Swift draws it. `cmux-design-core/src/toast/*` holds the center's rules (style, stack,
  timing, dedupe) and has no toast sites of its own.

Actionable means the toast offers a button, or its words name a step the person can take now. A failure that gives
no reason and no next step counts as not actionable, and so does a confirmation of a click the person just made.

## Agent pane (webview)

`A/` is `webviews/src/agent-session/acpmux/`. Each is a `pane.toast` with no buttons unless the row says otherwise.

### Failed click feedback (`DirectClient.transient`, sink `A/pane/paneSnapshot.ts:1606`)
| Source | Trigger | Text (key = English) | Tone | Button | Actionable? |
|---|---|---|---|---|---|
| A/direct.ts:4615 | acpmux refuses Stop | `queue.stopRefused` "Not stopped: {reason}" / `queue.stopRefusedPlain` "Couldn't stop this chat. It's still running." | error | no | yes: Stop again or wait |
| A/direct.ts:16887 | Take over fails | the refusal, else `watch.takeOverFailed` "Couldn't take over this session. Try again." | error | no | yes: try again |
| A/direct.ts:17213 | Fork fails | `notice.forkFailedReason` "Couldn't fork this chat: {reason}" / `notice.forkFailed` | error | no | yes: retry |

### Chat actions
| Source | Trigger | Text | Tone | Button | Actionable? |
|---|---|---|---|---|---|
| A/App.tsx:11265 | Subagent fork fails | `notice.forkFailedReason` / `notice.forkFailed` | error | no | yes: retry |
| A/pane/paneSnapshot.ts:2608 | `chat.forkTo` on a chat with no messages | `notice.forkNothingYet` "Nothing to fork yet. Send a message first." | neutral | no | yes: send first |
| A/pane/paneSnapshot.ts:2609 | `chat.forkTo` with no target | `notice.forkFailed` | error | no | no: no reason |
| A/pane/paneSnapshot.ts:2761 | `chat.side` split fails | `notice.forkFailedReason` / `notice.forkFailed` | neutral (a failure in neutral) | no | yes: retry |
| A/pane/paneSnapshot.ts:2691, :2693 | Side chat's prompt held (Computer Use) or refused | `prompt.notSent` "Not sent: {reason}" | error | no | yes: reason says what |
| A/pane/paneSnapshot.ts:2401 | Enabling a harness refused | `harnesses.enableUnavailable` "cmux couldn't enable this harness. Try again." | error | no | yes: try again |
| A/App.tsx:1603 | Unsettle with no client | `error.notOpen` "The agent connection is not open." | error | no | no: internal state |
| A/App.tsx:1606 | Unsettle refused | the refusal, else `settle.unsettleFailed` "Couldn't reopen this chat. Try again." | error | no | yes: try again |
| A/pane/chatMenu.ts:338 | Setting Auto fails | `auto.setFailed` "Auto could not be changed." | error | no | no: no reason |
| A/autoSession/AutoSessionBanner.tsx:142 | Auto leftover Show fails | `auto.leftover.showFailed` "The changes could not be shown." | error | no | no: no reason |
| A/autoSession/AutoSessionBanner.tsx:157 | Auto leftover Apply/Discard fails | `auto.leftover.applyFailed` / `.discardFailed` | error | no | no: no reason |
| A/header/terminalMoveRow.ts:105 | Move to terminal while busy | `chatMenu.moveToTerminalBusy` "Move to terminal once the chat is idle" | neutral | no | yes: wait for idle |
| A/header/terminalMoveRow.ts:105, :111 | Move to terminal release/open fails | `chatMenu.moveToTerminalFailed` "Couldn't move the chat to the terminal" | neutral (a failure in neutral) | no | no: no reason |
| A/App.tsx:2922 → A/paneToasts.ts:103 | Sender chip names a gone chat | `message.senderNotFoundOnHost` "Can't find {name}'s chat on {host}. It may have ended, or {host} is offline." / `message.senderNotFound` | neutral | no | partly: on-host form names a check |

### App actions the host refused (`sayActionRefusal`, `A/actionRefusal.ts`)
The text is the app's reason when it sends one, else `composer.offloadNotRun` "{action} isn't available for this chat".

| Source | Trigger | {action} | Tone | Button | Actionable? |
|---|---|---|---|---|---|
| A/App.tsx:1474 | Computer Use Set up refused | reason only | neutral | no | yes with a reason |
| A/App.tsx:2189 | Add Credits… refused | `access.addCredits` | neutral | no | no on fallback |
| A/App.tsx:4605 | Show all chats refused | reason only | neutral | no | yes with a reason |
| A/App.tsx:4614 | + menu Search chats/pages refused | `sidebar.search` / `composer.plusSearchPages` | neutral | no | no on fallback |
| A/App.tsx:4622 | SSH… / New Cloud Machine refused | reason only | neutral | no | yes with a reason |
| A/App.tsx:4634, :4638 | Move to Cloud / Bring Back Local refused or tab switched | `composer.moveToCloud` / `composer.bringBackLocal` | neutral | no | yes with a reason, else no |
| A/App.tsx:4647, :4650 | Move to… a machine refused or tab switched | `composer.moveToMenu` | neutral | no | yes with a reason, else no |
| A/place/usePlace.ts:32 (from App.tsx:1462, hybrid/HybridMounts.tsx:31, place/PlaceMounts.tsx:43/62/88, hybrid/useSessionInfoCloud.ts) | Place, priority, move cancel/retry, evacuate, bring back all refused | `place.label` | neutral | no | yes with a reason, else no |
| A/place/PlaceMounts.tsx:118 | AutoSize Upgrade: `cloud.plan.subscribe` fails | raw error, else `cloudStart.plans.subscribeFailed` "Couldn't open checkout." | neutral | no | no: raw error |
| A/pane/useCloudSend.ts:468 | Cloud start not run, no other surface says so | `composer.cloud` | neutral | no | no: no reason |

### Composer and turn
| Source | Trigger | Text | Tone | Button | Actionable? |
|---|---|---|---|---|---|
| A/App.tsx:1496 | Send held: Computer Use not ready | `computerUseSetup.title` / `.disabledTitle` / `.unavailableTitle` / `.remoteTitle` | neutral | no | partly: no Set up button |
| A/App.tsx:7624 | Dictation recording too large | `dictation.recordingTooLong` | neutral | no | no: FYI |
| A/App.tsx:7638 | Recording left out (too long, narrowband, elsewhere, not saved) | `dictation.recordingTooLong` / `.recordingNarrowband` / `.recordingElsewhere` / `.recordingNotSaved` | neutral | no | no: FYI |
| A/App.tsx:7640 | Recording from another chat | `dictation.recordingOtherChat` | neutral | no | no: FYI |
| A/App.tsx:8548 | `cmux cd` folder is not a folder | `composer.cmuxCdNotFolder` "{folder} is not a folder." | neutral | no | yes: pick a folder |
| A/App.tsx:9005 | Continue with nothing failed | `turn.nothingToContinue` | neutral | no | no |
| A/App.tsx:9008, :9009 | Continue/Retry fails | `retry.failed` "Couldn't retry" | neutral (a failure in neutral) | no | no: no reason |
| A/pane/paneSnapshot.ts:917 → A/debug.ts:493 | Debug/automation `toast(text)` | caller's | neutral | no | no: dev hook |

### Page stack (has buttons, never native)
| Source | Trigger | Text | Tone | Button | Actionable? |
|---|---|---|---|---|---|
| A/settledToasts.ts:93 (decided by `cmux-tui/crates/acpmux/src/hub/auto_settle.rs`) | acpmux settles a chat while the pane is in front, 5 s | `settle.toast` "Settled: {title} — {reason}" / `settle.toastPlain` | undo | Undo (Cmd+Z) / Open | yes |
| A/share/ShareControl.tsx:119 | Copy link | `share.toast.public` "Public link copied" (+ detail) / `share.toast.invite` "Invite link copied" (+ detail) | neutral | Manage links | no: confirms a click |
| webviews/src/pages/feed/store.ts:527 | Feed refuses an item action | `owner.moving` "Moving to the cloud. Try again." / `owner.disconnected` / `owner.refused` | neutral | no | partly: only `moving` |
| webviews/src/browser-chrome/cookie-import/CookieImportCard.tsx:28 | Browser offers to import Chrome sign-ins | "Import sign-ins from Google Chrome" | neutral | Import / Not now / Never | yes |

### In the pane, not toasts
- Transcript notice lines (`client.notice`): A/pane/paneSnapshot.ts:1932, 1938, 2031, 3109, 3183; A/direct.ts:12988, 13878.
  A/direct.ts:16917 is where `transient` falls back to the transcript with no toast sink.
- `PaneNotices.transcript` has no callers.
- webviews/src/diff-viewer/git.ts:79 goes to the diff viewer's copy-feedback line, not a toast.
- A/MoveLanded.tsx and A/toastAvoidance.ts only lay out or position the native toast.

Webview: 45 sites, 25 actionable (17 of those only partly, or only when the app sends a reason).

## Rust, CLI and app-op routes

| Source | Trigger | Text | Lands in (Swift) | Actionable? |
|---|---|---|---|---|
| cmux-tui/crates/cmux-agent-pane-policy/src/page_request.rs:396 | Webview `pane.toast` | the page's | AgentPaneModel+Header.swift:296, `agentPane.<group>`, untagged | per page row above |
| cmux-tui/crates/cmux-app-closed-tabs/src/undo.rs:14, ops.rs:491; cmux-layout-reducer-ffi/src/window_rules.rs:84 | Closing tabs / a window; at most one new per id per 30 s | "Closed N tabs" | CloseUndoToasts.swift:294 | yes: Undo |
| cmux-tui/crates/cmux-cloud-start-core/src/moves/landed.rs:208 (FFI `cloud_move_landed_toast`, cloud_move.rs:871) | Move to Cloud landed with paths left on this Mac | "{headline}. This chat now runs on X. {summary}." | **no Swift caller; only FFI tests call it** | no; unwired |
| cmux-tui/crates/cmux-cloud-handlers/src/decide.rs:517, 527 | An agent's cloud change ran | none (`toast: false`) | log only | n/a: already silent |
| cmux-tui/crates/acpmux host update → CmuxNextAgentPane/DaemonUpdateBoard.swift:220-226 | Peer daemon update failed / no answer | "Couldn't update %1$@: %2$@" | board row, no toast | n/a: not a toast |
| cmux-cloud-start-core machine update → CmuxNextApp/Cloud/CloudMachineUpdate.swift:35-47 | Updating cmux on a cloud machine | "Updating cmux on X…" → "Couldn't update cmux on %1$@: %2$@" | CloudMove.swift:445, one-window | partly: failure has Retry; progress no |
| cmux-tui/crates/cmux-cloud-machine/src/github_setup.rs | GitHub setup on a machine | app-worded | GitHubConnections+Completion.swift:61, 74 | yes: Retry |
| cmux-tui/crates/cmux-tui-core/src/apps/provider.rs:71; cmux-app-manifest/src/capabilities.rs:79 | An app calls `cmux.toast({title, message?, tone?})`, capability `toast.show`, no grant needed | app's title, detail "from <app>" | CmuxNextApps/Operations/ToastAppOps.swift, `app:<app>`, 6 s, untagged | no: one-way |
| CmuxNextDaemonService/CatalogRequestHandlers.swift:89 | Any action-catalog request that ran (palette, `cmux action`, an agent) | the action's title | AppServices+CatalogRequestHost.swift:14, `catalogRequest`, 3 s | no: echoes what just ran |
| CmuxNextSidebar/AutoArchive/AutoArchiveCoordinator.swift:215, 244 | Auto-archive of idle workspaces, or by hand | "Archived N idle workspaces" | AppServices+AutoArchiveHost.swift:14, `showUndo` | yes: Undo |
| CmuxNextApp/Handlers/CLIInstallHandlers.swift:108 | `cmux` CLI install/uninstall, replace offer | outcome; offer has Replace, 12 s | `cli-install` | offer yes; outcome no |
| CmuxNextAppTry/CLIRowToast.swift:57 | Palette row that runs the bundled CLI | Running… → outcome | one id per row | no (a failure is worth seeing) |
| CmuxNextApp/Control/DebugToast.swift:62, 70, 100 (`cmux debug toast`, AppControl.swift:592) | Automation | caller's | **tagged `.person`: always draws** | no: debug only |
| cmux-action-catalog/src/catalog/notification.rs:15; settings.rs:1065, 1079 | `toasts-show-hidden`, `debug-toast-tuning`, `debug-toast-playground` | controls for toasts | catalog | n/a: not toasts |

How an outside caller raises one:
- An app uses `cmux.toast`, and that toast is untagged.
- An agent or script can use `cmux debug toast {show:…}`, which is tagged `.person` and always draws.
- `cmux action` also works; it echoes the `catalogRequest` notice untagged.

Untagged notices with no action draw only inside a person's action. Outside one they go to the log.

Rust/CLI/app-op: 15 sites, 5 actionable.

## Native app (Swift)

SWIFT_SECTION
