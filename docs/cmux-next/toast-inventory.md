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
| Packages/macOS/CmuxNext/Sources/CmuxNextBrowser/UI/BrowserCookieImportCard.swift (native) | Browser offers to import Chrome sign-ins | "Import sign-ins from Google Chrome" | neutral | Import / Not now / Never | yes |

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

`S/` is `Packages/macOS/CmuxNext/Sources/`. "untagged" means no `cause:` is set: the toast draws inside a person's
action or when it has a real action button, and goes to the log otherwise. Details (`revealsDetails`) is not a real
action.

### Close, undo, archive
| Source | Trigger | Text | Cause | Button | Actionable? |
|---|---|---|---|---|---|
| S/CmuxNextApp/Handlers/CloseUndoToasts.swift:308 | Close tabs | `handlers.misc.closed.toast` "Closed “%@”" / `…toastTabs` | untagged | Undo | yes |
| S/CmuxNextApp/Handlers/WorkspaceGroupClose.swift:55 (from :42, WorkspaceBulkClose.swift:134, WorkspaceSelectionClose.swift:48) | Close a group, bulk, or selected workspaces | `workspaceGroup.closedToast` / `workspaces.closedToast` "Closed N workspaces" | untagged | Undo | yes |
| S/CmuxNextApp/Handlers/WorkspaceGroupUndo.swift:44 | Ungroup / delete a group | `workspaceGroup.ungroupedToast` / deletedToast | untagged | Undo | yes |
| S/CmuxNextApp/Handlers/RoomStrings.swift:122 | Delete a space | `rooms.deletedToast` "Space “%@” deleted" | untagged | Reopen | yes |
| S/CmuxNextAgentLanes/AgentPriorityChats.swift:332 | Archive a chat from the priority sidebar | `sidebarSections.priority.archivedToast` | untagged | Undo | yes |
| S/CmuxNextApp/AppServices+AutoArchiveHost.swift:14 ← S/CmuxNextSidebar/AutoArchive/AutoArchiveCoordinator.swift:215 | Idle auto-archive timer | `autoArchive.toast.archived` "Archived N idle workspaces" | untagged (timer) | Undo | yes, though the person did not cause it |
| same ← AutoArchiveCoordinator.swift:244 | Archive by hand | `autoArchive.byHand.toast` | untagged | Undo | yes |
| S/CmuxNextHomeEngine/HomeListActions.swift:85 | Delete a Home conversation | `handlers.misc.home.conversationDeleted` | untagged | Undo | yes |
| S/CmuxNextApp/Stash/StashHandlers.swift:189 | Stash tabs/workspaces | `stash.saved` "Saved to Stashed Tabs" | untagged | Undo | yes |
| S/CmuxNextHistoryPages/StashPageProvider.swift:117 | Delete a stash | `stash.deleted.tab` / `.group` | untagged | Undo | yes |
| S/CmuxNextApp/Remote/RemoteForgetUndo.swift:19 | Forget an SSH machine | `remote.forgot.toast` "Forgot %@" | untagged | Undo | yes |
| S/CmuxNextSidebar/Logic/ClosingWorkspaces.swift:45 | Daemon refuses a workspace close | `sidebar.close.refused` or the daemon's reason | untagged | no | no |

### Refusals and errors
| Source | Trigger | Text | Cause | Button | Actionable? |
|---|---|---|---|---|---|
| S/CmuxNextFocusUI/Refusals/RefusalHUD.swift:44 ← S/CmuxNextApp/Handlers/AppActionContext+Targets.swift:34 (~468 `.refuse(` sites) | A key or menu action refuses ("Not enough room to split this column") | the reason, 4 s | untagged | Sign In when the reason asks | mostly no |
| RefusalHUD ← AppActionContext+Targets.swift:40 | Daemon rolled back a local change | rollback notice | untagged | no | no |
| RefusalHUD ← AgentChatKeyHandlers.swift:35, LinkHandlers.swift:52, ChatsOpenCoordinator.swift:24/63, DeepLinkNavigator.swift:142/164, AgentHandlers.swift:471 | Chat key, link, chat open, deep link failed | reason or `localizedDescription` | untagged | Sign In when asked | mostly no |

### Cloud
| Source | Trigger | Text | Cause | Button | Actionable? |
|---|---|---|---|---|---|
| S/CmuxNextApp/Cloud/CloudMove.swift:137/139/234 (via :442) | Move to Cloud starts / progresses | `CloudMoveStrings.moving` + line, working | untagged | no | no: progress |
| CloudMove.swift:150 | Move done | `CloudMoveStrings.moved(machine)` | untagged | no | no |
| CloudMove.swift:194 | Move failed | failure | untagged | Retry when retryable | yes with Retry |
| S/CmuxNextApp/Cloud/CloudBringBack.swift:110/112/221 | Bring back starts / progresses | `CloudBringBackStrings.bringing`, working | untagged | no | no: progress |
| CloudBringBack.swift:125 | Bring back done | `broughtBack` / `moved` | untagged | no | no |
| CloudBringBack.swift:165 | Bring back failed | failure | untagged | Retry when retryable | yes with Retry |
| S/CmuxNextApp/Cloud/CloudPresenter.swift:23 ← ChiefMoveHandlers.swift:106, CloudGitHubHandlers.swift:53/62, CloudHandlers+Browser.swift:277, CloudHandlers+Results.swift:34 | A Cloud command's result | "%title: %first line" | untagged | Copy when copyable | partly |
| CloudPresenter.swift:31 ← CloudHandlers+Account.swift:273 | Diagnostics report | title + summary | untagged | Copy details | weak |
| S/CmuxNextApp/AppActions+Workspaces.swift:214 | Workspace opened on a Cloud machine | cloudNotice | untagged | no | no |
| AppActions+Workspaces.swift:300 | First close of a Cloud workspace | `cloud.workspace.closeKeepsMachine` "The Cloud machine is kept…" | untagged | no | no: explains |
| S/CmuxNextCloudUI/CloudChangeRequest.swift:58 | Cloud change request answered | title, 3 s | person | no | no: confirms |
| S/CmuxNextAccounts/GitHubConnections+Completion.swift:61 | GitHub connect returns | `CompletionNotice.message` | untagged | Retry / Connect GitHub | yes |
| GitHubConnections+Completion.swift:74 | Finishing connect failed | `github.completeNoAnswer` "…Try again." | untagged | no | half: no button |

### Crash, recovery, state loss
| Source | Trigger | Text | Cause | Button | Actionable? |
|---|---|---|---|---|---|
| S/CmuxNextApp/Crash/CrashRecoveryService.swift:93 | Launch after a crash | `app.restart.notice` "cmux restarted after a problem.", stays | untagged | Report / Show Crash Log | yes |
| S/CmuxNextApp/Quit/RecoveryNotice.swift:17 | Recovered unsaved draft | "Recovered unsaved changes in …" | untagged | Open | yes |
| S/CmuxNextApp/Handlers/FilePageHandlers.swift:40 | Restored draft's file changed on disk | `filePages.restoreConflict` | untagged | no | weak: warns |
| S/CmuxNextApp/Pages/Files/FilePageService.swift:240 | File too large for crash recovery (once per file) | `filePages.noRecovery` | untagged | no | no |
| S/CmuxNextAgentPane/AgentPaneStateLoss.swift:136 | Unsent draft lost at quit | draft-lost notice | background | no | no: log only, never drawn |
| AgentPaneStateLoss.swift:140 | iPhone pairing seal cleared | "iPhone pairing changes were lost… Pair again." | background | no | no: log only, never drawn |
| S/CmuxNextDaemonRecovery/DaemonRecoveryNotice.swift:118 | Daemon failed to start | `DaemonRecoveryStrings.startFailed`, stays | untagged | Restart | yes |
| S/CmuxNextApp/HostPressure/HostPressureIndicatorView.swift:236 | Host load critical (once per spell) | `hostPressure.banner` "This Mac is overloaded: %@", stays | untagged | Show Details | yes |

### Updates
| Source | Trigger | Text | Cause | Button | Actionable? |
|---|---|---|---|---|---|
| S/CmuxNextApp/ServerUpdates/ServerUpdatePresenter.swift:105 | Server update available/needed | `notice.toastMessage`, stays | untagged | Restart… | yes |
| ServerUpdatePresenter.swift:132 | Server restart outcome | outcome | untagged | Retry on failure | yes on failure |
| S/CmuxNextUpdater/UpdateStatusAction.swift:15 | `updates.status` run | status, 3 s | untagged | no | no |

### Import and onboarding
| Source | Trigger | Text | Cause | Button | Actionable? |
|---|---|---|---|---|---|
| S/CmuxNextApp/Bookmarks/BookmarkBrowserImport.swift:184 | Bookmark import done | summary | untagged | Undo when added | yes |
| S/CmuxNextApp/Onboarding/BrowserFileImport.swift:53 ← :47 | Browser file import failed | failures | untagged | no | no |
| same ← BrowserFileImport+Archive.swift:64 | History imported | `import.files.historyImported` | untagged | no | no |
| same ← OnboardingHandlers.swift:26 | Imported profile removed | removalText | untagged | no | no |
| same ← OnboardingService.swift:64 | Cookie sync stopped | sync-stopped | untagged (background) | no | no: log only |
| same ← AppServices+AgentShareHost.swift:25 | Agent share notice | message | untagged | no | no |
| same ← AgentHandlers.swift:100 | Git repository action announce | message | untagged | no | no |
| S/CmuxNextImportCards/ClassicImportPrompt.swift:56 ← OnboardingHandlers.swift:199 | Classic import result | summary | untagged | Import Again | sometimes |
| S/CmuxNextImportCards/ConductorImport.swift:214 ← :61/71/83/150/152/154 | Conductor import result | `conductorImport.toast.*` | untagged | no | no |
| S/CmuxNextImportCards/MoveToAutoCloudImport.swift:217 ← :122/126/142/157/160 | Move-to-AutoCloud import result | moved / allMoved / nothing / unfinished / failed | untagged | no | no |
| S/CmuxNextCookieImport/CookieImportService.swift:129 | Cookie import done | `cookieImport.toast.done` | untagged | no | no |
| S/CmuxNextApp/Onboarding/BrowserImportConflictOffer.swift:15 | Password import conflicts | `PasswordCSVStrings.conflicts(n)` | untagged | Replace | yes |
| BrowserImportConflictOffer.swift:31 | Replace done/failed | result | untagged | no | no |
| S/CmuxNextApp/Onboarding/PasswordCSVFiles.swift:119 | CSV import with conflicts | summary | untagged | Replace | yes |
| PasswordCSVFiles.swift:161 | CSV moved to Trash | `passwords.csv.trashed` | untagged | Undo | yes |
| PasswordCSVFiles.swift:173 | CSV left in place | `plaintextWarning` | untagged | Move to Trash | yes |
| S/CmuxNextApp/SessionTransfer/SessionMoveFromBuild.swift:63 | Session moved from another build | outcome.notice | untagged | no | no |

### Settings, customize, appearance
| Source | Trigger | Text | Cause | Button | Actionable? |
|---|---|---|---|---|---|
| S/CmuxNextSettings/SettingsDiagnosticToasts.swift:101 | Bad or refused setting in cmux.json | diagnostic | untagged (often a file watch) | Open File / Show in Settings | yes |
| S/CmuxNextPages/CustomizeDoctorNotice.swift:114 | Customize doctor finds problems | doctor line | untagged | Review | yes |
| S/CmuxNextPages/CustomizeExperiments.swift:80 | Turning off experiments failed | `customizeExperiments.turnOffFailed` | untagged | no | no |
| S/CmuxNextApps/Customization/CustomizeTryOnPage+Revert.swift:21 | Revert run | action title, 3 s | untagged | no | no: echo |
| S/CmuxNextAgentLanes/CustomSidebarToggle.swift:65 | Custom sidebar created | `customSidebar.created` + path | untagged | no | weak |
| S/CmuxNextApp/Handlers/KeymapHandlers.swift:47 | Base keymap applied (text from Rust `keymap_toast`) | `keymap.title` "Base Keymap: %@" | untagged | Undo when changed | yes |
| S/CmuxNextApp/Handlers/NowPlayingCardHandlers.swift:56 | Media card off | `nowPlaying.toast.disabled` | untagged | Undo | yes |
| S/CmuxNextApp/Handlers/FilePageHandlers.swift:83 | Editor settings copied | `filePages.editorSettings.copied` | untagged | no | no |
| S/CmuxNextApp/Density/DensityController.swift:85 | Density changed | "Density: %@", 3 s | untagged | no | no: echo |
| S/CmuxNextDesign/Toast/SurfaceZoomIndicator.swift:13 | Zoom | "NN%", 1 s | untagged | no | no: live feedback |

### Hints
| Source | Trigger | Text | Cause | Button | Actionable? |
|---|---|---|---|---|---|
| S/CmuxNextTerminal/TerminalSelectionHint.swift:55 | Drag in a terminal with mouse reporting on | `terminal.selectionHint` "Option or Shift + drag selects text" | untagged | no | yes: teaches a modifier |
| S/CmuxNextLayout/Views/DividerDrag+Hint.swift:49 | Divider drag | hint, 30 s | untagged | no | weak |

### CLI, dev tools, palette, apps
| Source | Trigger | Text | Cause | Button | Actionable? |
|---|---|---|---|---|---|
| S/CmuxNextApp/Handlers/CLIInstallHandlers.swift:108 | CLI install result / replace offer | install message | untagged | optional (Replace, fix PATH) | yes with the action |
| S/CmuxNextAppTry/CLIRowToast.swift:57 ← AppTryActions.swift:46/52 | `cmux app try` run / undo | `appTry.running` then last stdout line | untagged | no | no |
| CLIRowToast ← S/CmuxNextApp/Handlers/LiveWebHandlers.swift:34/60/67/68/94 | Live web/Swift start, stop, fallback, failure | `liveWeb.*` | untagged | no | no |
| CLIRowToast ← AppServices+PaletteVerbHost.swift:21 ← CmuxNextDaemonService/PaletteVerbActions.swift:96/167/172 | Palette verb result | `paletteVerb.*` | untagged | no | no |
| S/CmuxNextApp/AppServices+CatalogRequestHost.swift:14 ← CmuxNextDaemonService/CatalogRequestHandlers.swift:89 | Daemon/agent runs a catalog action | action title, 3 s | untagged | no | no: echo |
| S/CmuxNextAppInstallLink/AppInstallLink.swift:130 | App install link | result | untagged | no | no |
| S/CmuxNextApps/Operations/ToastAppOps.swift:67 | An app's `cmux.toast` | title + "From %@" | untagged | no | no |
| S/CmuxNextApp/Home/HomeHostView+StopAll.swift:36 | Stop All Agents in Home | `HomeStopAllStrings.message` | untagged | Restart when subagents stopped | sometimes |

### Agent pane bridge and remote
| Source | Trigger | Text | Cause | Button | Actionable? |
|---|---|---|---|---|---|
| S/CmuxNextAgentPane/AgentPaneModel+Header.swift:301 → AgentPaneView.swift:426 | Webview `pane.toast` | page text, `agentPane.<group>` | untagged | no | per webview rows |
| S/CmuxNextMacScreen/CmuxRemote/CmuxRemoteShareNotice.swift:50 | Another device views this Mac's screen | "Shared by …" | untagged (remote event) | no | no |
| S/CmuxNextMacScreen/CmuxRemote/CmuxRemoteAgentShare.swift:79 | Remote agent sharing | message | untagged | Turn Off | yes with the button |

### Debug only
| Source | Trigger | Text | Cause | Button | Actionable? |
|---|---|---|---|---|---|
| S/CmuxNextApp/Control/DebugToast.swift:70/87/100 | `cmux debug toast` | arbitrary | person | varies | n/a |
| S/CmuxNextNotifications/ToastActions.swift:95-97 | Toast tuning debug action | samples | untagged | fake Undo/Details | n/a |
| S/CmuxNextDesign/Toast/Playground/* | Toast Playground | samples | n/a | varies | n/a |

### Toast-shaped, not through `CmuxToastCenter` (not counted)
- Browser page notice: S/CmuxNextBrowser/UI/BrowserNoticeView.swift:44 draws a `CmuxToastView` in the page, fed by
  ~20 `showNotice` sites (BrowserHandlers.swift:82/248/250, BrowserDesignModeController.swift:58/93/246,
  TabContentCache+Deferred.swift:17/55, BrowserPageRequests.swift:217/231/239, BrowserWaitingNotice.swift:12).
- Home transcript notice line: S/CmuxNextHome/NativeTranscript/HomeNativeTranscriptView.swift:573.
- Palette row notice: S/CmuxNextPalette/PaletteShortcutRecorder.swift:25.
- Tab icon undo: S/CmuxNextApp/Handlers/IconHistory.swift:55 only pushes an undo step.

Native: 86 call sites, 37 actionable (35 yes, 2 sometimes).

## Totals and what the other parts can take from this

| Layer | Sites | Actionable |
|---|---|---|
| Agent pane (webview) | 45 | 25 (17 partly) |
| Rust, CLI, app ops (overlaps the native rows it lands in) | 15 | 5 |
| Native (Swift) | 86 | 37 |

The undo, retry, restart and report toasts are the actionable ones. The rest fall into a few classes:
- **Echoes of what the person just did:** density, zoom, revert, the `catalogRequest` echo, share link copied,
  cookie import done.
- **Progress lines:** cloud move and bring back, `cmux app try`, live web.
- **Failures with no reason:** `auto.setFailed`, `retry.failed`, `chatMenu.moveToTerminalFailed`, RefusalHUD's
  generic refusals, plus the `sayActionRefusal` fallback.
- **FYI notes:** dictation recordings, Cloud workspace kept, history imported.

Specific findings:
- `cloud_move_landed_toast` (Rust FFI) has no Swift caller.
- `cmux debug toast` is tagged `.person` and so always draws.
- `pane.toast`, app `cmux.toast` and the catalog echo are untagged. They draw whenever a person's action is
  running, not only for that action.
- Several webview failures are drawn in the neutral tone: `chat.side`, move to terminal, and the refusal fallbacks.
- The auto-archive timer's toast draws because it has Undo, though no person caused it.
