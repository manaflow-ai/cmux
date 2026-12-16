# cmux-next iOS → Android parity matrix

This is the source-of-truth inventory for the Android clone. Every row is an acceptance
contract. Android must implement the same user-visible screen, state transitions, transport
semantics, and gestures. `Source` points to the iOS implementation that defines behavior.
A row is green only after Android behavior tests and a screenshot/video comparison pass.

## Status vocabulary

- **Green** means Android and iOS behavior are verified equivalent.
- **In progress** means Android code exists but comparison evidence is incomplete.
- **Open** means Android work or evidence is still required.
- Mac-only hardware/chrome is intentionally excluded from Android UI, but its paired-phone
  protocol behavior remains required.

## Launch, identity, onboarding and shell

| ID | Surface / flow | Required states and behavior | Source | Android |
|---|---|---|---|---|
| LA-01 | Launch handoff | Launch mark, cut/fade into restored destination, reduce-motion behavior, stale preview cleanup | `CmuxMobileShell/RootView.swift`, `LaunchBandMeter.swift`, `CmuxMobileArtifacts/ManagedPreviewFile.swift` | Open |
| LA-02 | Auth resolution | Loading, signed-out, signed-in, expired token, network failure, restored account | `CmuxMobileAuth/CmuxMobileAuthModel.swift`, `CmuxMobileModel/AccessTokenExpiry.swift` | Open |
| LA-03 | Welcome | Intro animation, dark/light, email sheet, error, initial-email deep link, CTA | `CmuxMobileOnboarding/Welcome.swift`, `WelcomeGlide.swift`, `EmailSignIn.swift` | Open |
| LA-04 | Sign-in methods | Apple, Google, GitHub, email code, resend, invalid/expired code, cancel | `CmuxMobileOnboarding/EmailSignIn.swift`, `EmailCodeEntry.swift`, `SignInMethodGlyph.swift` | Open |
| LA-05 | First-run setup | Personal/team choice, team create, existing team select, no Macs, never paired, approval states, retry, sign out | `CmuxMobileOnboarding/Setup.swift`, `FirstRun.swift`, `PairMacCallToAction.swift` | Open |
| LA-06 | Permission onboarding | Local network, notifications, camera, microphone, Photos, Face ID, denied and later retry | `CmuxMobileOnboarding/PermissionsOnboardingPage.swift`, `PermissionsOnboardingModel.swift`, `LocalNetworkPrompt.swift` | Open |
| LA-07 | Pair Mac | QR scan, 4+4 manual code, invite URL, invalid/expired code, approval prompt, connected/declined/unavailable | `CmuxMobileOnboarding/PairMacCallToAction.swift`, `CmuxMobileSettings/PairCodeScanner.swift`, `CmuxMobileLive/LinkPairing.swift` | Open |
| LA-08 | Root tabs | Chief, Workspaces, optional Feed gate, Settings, separate Search action, badges, tab re-tap pops stack | `CmuxMobileShell/ShellModel.swift`, `Screens.swift`, `ShellTabs.swift`, `TabBadges.swift` | Open |
| LA-09 | Teams sidebar | Drawer open/close by button and swipe, team list, selected team, create team, invite, settings/account footer, scrim | `CmuxMobileShell/SidebarContainer.swift`, `TeamSidebar.swift`, `CmuxMobileDesign/TeamDrawerSwipe.swift` | Open |
| LA-10 | Deep links | `cmux-dev://switch`, pair URLs, notification routes, open workspace/tab/chat, cold and warm launch | `CmuxMobileShell/OpenedURL.swift`, `ShellModel+Navigation.swift`, `DeepLinkUITests.swift` | Open |
| LA-11 | App lock and lifecycle | Face ID lock, foreground/background, push headless session, scene restoration, credential-free relaunch | `CmuxMobileShell/AppLock.swift`, `RootView.swift`, `CmuxMobileNotifications/PushReplies.swift` | Open |

## Workspaces, tabs and navigation

| ID | Surface / flow | Required states and behavior | Source | Android |
|---|---|---|---|---|
| WS-01 | Workspace list | Loading, loaded, empty, offline, reconnecting, updating, error/retry, close-under-you notice | `CmuxMobileWorkspaces/WorkspacesList.swift`, `WorkspacesListPages.swift`, `OfflineMacEmptyState.swift` | Open |
| WS-02 | Mac filter | One Mac, many Macs, selected Mac remembered per team, disconnected Mac, all allowed filter behavior | `CmuxMobileModel/MacFilter.swift`, `CmuxMobileLive/LiveWorkspaceArrangement.swift` | Open |
| WS-03 | Workspace rows | Name, icon, groups, collapse/expand, unread/attention, swipe actions, menus, search | `WorkspacesList.swift`, `WorkspaceListGrouping.swift`, `WorkspaceListMenus.swift`, `WorkspaceGroupFolds.swift` | Open |
| WS-04 | Workspace lifecycle | Create, duplicate, rename, delete/close, refusal reason, folder trust, start Mac, reconnect | `LiveWorkspaceCreation.swift`, `LiveWorkspaceDuplicate.swift`, `WorkspaceCreation.swift`, `ShellModel+FolderTrust.swift` | Open |
| WS-05 | Workspace container | Compact push stack, wide split detail, fold/unfold preservation, list-hidden/list-shown, close/back | `CmuxMobileShell/Screens.swift`, `WorkspacePages.swift`, `WorkspacesLaunchState.swift` | Open |
| WS-06 | Tab overview | Grid/cards, scroll, reorder, close swipe, long press menu, selected card, memory labels, empty/new tab | `Packages/iOS/CmuxTabsKit`, `Workspaces/TabMoveAndGroupSheets.swift`, `WorkspaceTabsSource+ContentPaging.swift` | Open |
| WS-07 | Tab strip | Tab chips, badges, history, plus always available, active indicator, drag/reorder, hidden/visible bar | `NativeBrowserTabs.swift`, `TabHistoryDemoRoot.swift`, `TabBarVisibility.swift`, `PagedTabStripUITests.swift` | Open |
| WS-08 | Tab kinds | New tab, terminal, agent chat, native browser, streamed browser, streamed simulator, screen sharing, terminal chat | `WorkspaceTabsSource.swift`, `WorkspaceTabPage.swift`, `TerminalTabContent.swift`, `NativeBrowserPage.swift` | Open |
| WS-09 | Content paging | Horizontal page swipe threshold/fling/rubber-band, keyboard rule, VoiceOver tab paging, developer switch off | `WorkspaceTabsSource+ContentPaging.swift`, `ContentPagingUITests.swift`, `CmuxMobileDesign/EdgeBackSwipe.swift` | Open |
| WS-10 | Back navigation | Leading 20pt edge pop, mid-screen content owns gesture, cancelled swipe preserves keyboard/dock/scroll | `WorkspaceBackSwipe.swift`, `EdgeBackSwipe.swift`, `WorkspaceEdgeBackSwipeUITests.swift` | Open |
| WS-11 | New tab | Empty state, address/agent picker, default agent, unavailable/refused, plus action | `WorkspaceTabsSource+NewTabNow.swift`, `NewTabLiveProbe.swift`, `AgentChooser.swift` | Open |
| WS-12 | Panes | Split/strip panes, pane focus, resize, close, pane toolbar and page menu | `PanesScreen.swift`, `WorkspaceTabsSource+Panes.swift`, `StripPanesMatrixUITests.swift` | Open |
| WS-13 | Workspace compose | New workspace button, glyph/icon picker, disabled/dimmed, team colors, keyboard behavior | `WorkspaceComposeButton.swift`, `WorkspaceIconPicker.swift`, `ComposeGlyphs.swift` | Open |
| WS-14 | Grouping | Group create/rename/move/collapse, empty folded group, group page, drag semantics | `TabGroupPage.swift`, `WorkspaceTabsSource+GroupsScreens.swift`, `EmptyGroupFoldUITests.swift` | Open |

## Terminal

| ID | Surface / flow | Required states and behavior | Source | Android |
|---|---|---|---|---|
| TE-01 | Terminal attach | Attach/new session, reconnect, closed-under-you, stale/remote session, permission/refusal | `DaemonTerminalSession.swift`, `TerminalAttach.swift`, `TerminalUpgrade.swift` | Open |
| TE-02 | Ghostty rendering | ANSI/UTF-8, colors/theme, cursor, selection, links, scrollback, alternate screen, wide grid | `GhosttyTerminalTabContent.swift`, `TerminalFeed.swift`, `TerminalOutputLane.swift`, `TerminalSizing.swift` | Open |
| TE-03 | Terminal input | Key events, IME, paste, interrupt, Return, composing text, predictive echo, typing while streaming | `CmuxMobileTerminal/`, `TerminalPasteKeyUITests.swift`, `TerminalTypingWhileStreamingUITests.swift` | Open |
| TE-04 | Composer | Empty/typed, multiline growth, scroll draft, send/stop, keyboard pin, attachments, plus menu, mic/voice | `TerminalComposerBar.swift`, `TerminalComposerDockUITests.swift`, `ChatComposer.swift`, `ComposerReturnPolicy.swift` | Open |
| TE-05 | Key bar | Custom keys, horizontal scroll, edge fades, customize editor, row height, keyboard toggle | `KeyBarCatalogSection.swift`, `KeyBarCustomizeUITests.swift`, `TerminalKeyRowEdgesUITests.swift` | Open |
| TE-06 | Joystick and controls | TUI joystick, arrow/escape/tab/control keys, keyboard toggle, toolbar sizing | `Joystick.swift`, `GridControls.swift`, `TerminalTUITabCaptureUITests.swift` | Open |
| TE-07 | Terminal sizing | Fit to phone, Mac grid, narrow/wide grid, resize demo, policies and persisted choice | `HostSizePolicyChannel.swift`, `TerminalSizingPages.swift`, `design/terminal-fit-to-phone.md` | Open |
| TE-08 | Find and links | Find query, case/full-word/regex, selection, link notice/open, scroll to match | `TerminalLinkCheck.swift`, `TerminalFind` sources, `TerminalLinkSelectionUITests.swift` | Open |
| TE-09 | Terminal tabs | Tab dock, switch, close guard, history, keyboard persistence, chat face/relaunch | `TerminalTabDockUITests.swift`, `TerminalChatFaceRelaunchUITests.swift`, `TerminalOriginalResetUITests.swift` | Open |
| TE-10 | Terminal agent Feed | Finished/failed/approval/question cards, prompt/answer text, reply to terminal, sending/error status | `TerminalFeed.swift`, `TerminalQuestion.swift`, `AgentCLIHybrid*`, `verify/terminal-feed-parity.md` | Open |
| TE-11 | Terminal protocol | daemon events, terminal byte stream, resize claims, projection, hybrid cell frames, scrollback window | `DaemonTerminalEvents.swift`, `AgentCLIHybridFrame.swift`, `design/terminal-fit-to-phone.md`, `rust/crates` | Open |

## Agent chat and transcript

| ID | Surface / flow | Required states and behavior | Source | Android |
|---|---|---|---|---|
| AC-01 | Agent chat list | Workspaces grouped chats, empty/loading/error, search, new chat, status and unread | `AgentChatsScreen.swift`, `AgentChatsList.swift`, `AgentSessionDirectory.swift` | Open |
| AC-02 | Agent picker | Harness/model/config/effort selection, unavailable choices, empty tab, remember last picks | `AgentChooser.swift`, `AgentNewChatChoices.swift`, `AgentConfigChoice` | Open |
| AC-03 | Transcript | User/assistant turns, streaming, markdown, tables, code, links, images, video, notices | `AgentChatScreen.swift`, `ChatTranscriptRows.swift`, `TurnDisplay.swift`, `MarkdownView.swift` | Open |
| AC-04 | Tool calls | Read/edit/write/bash/search/web/task/todo/MCP rows, expanded/collapsed, output cut, images, failure | `ToolViews.swift`, `MacToolRun.swift`, `ToolOutputCut.swift`, `AgentToolOutputParityUITests.swift` | Open |
| AC-05 | Approval and questions | Permission card, allow/deny, question options, free text, Face ID/push, answered summary | `AgentIncoming.swift`, `AgentChatPermissions`, `NextStepAsk.swift`, `QuestionDrafts.swift` | Open |
| AC-06 | Composer | Draft, send, stop, return policy, model pill, plus menu, files/photos, plan/permission/commands, voice | `ChatComposer.swift`, `ChatPlusMenu.swift`, `ChatCommandViews.swift`, `PlanMode.swift` | Open |
| AC-07 | Chat navigation | Find bar, jump bottom, scroll-to-top, older-page paging, new-message pill, keyboard dock, interactive dismissal | `AgentChatFindBar.swift`, `ChatJumpTop.swift`, `ChatTranscriptList.swift`, `ChatKeyboardDock.swift` | Open |
| AC-08 | Chat actions | Copy, share, retry, more menu, audit copy, reply thread, select text, zoom, link routing | `ChatNativeRowActions.swift`, `ChatLinkRouter.swift`, `TranscriptZoomHold.swift`, `ReplyThreadUITests.swift` | Open |
| AC-09 | Agent lifecycle | Start/send-on-send, stop, reconnect, reattach, subagents, compaction, checkpoints, session meters | `AgentChatStore.swift`, `AgentChatLauncher.swift`, `ChatReattachTimeline.swift`, `Subagents.swift`, `SessionMeters.swift` | Open |
| AC-10 | Agent voice | Voice mode, spoken response, recording/transcription state, call bar | `AgentChatVoiceSource.swift`, `AgentVoiceBar.swift`, `CmuxMobileVoice/*` | Open |

## Chief, Home and cloud

| ID | Surface / flow | Required states and behavior | Source | Android |
|---|---|---|---|---|
| CH-01 | Chief/Home list | Pinned grid ≤9, rows, unread/marked, mute, search drawer, empty, compose | `ChiefHome.swift`, `MacHome.swift`, `HomeChiefs.swift`, `verify/home-parity.md` | Open |
| CH-02 | Chief conversation | Direct transcript, header/service line, send times drawer, typing, reply, read/unread | `ChiefConversationScreen.swift`, `ChiefSession.swift`, `chief-parity.md` | Open |
| CH-03 | Chief compose | New Message directory, Chief/agent recipients, invalid token, one vs many recipient routing | `ChiefCompose.swift`, `ChiefDirectory` in `ChiefSession.swift` | Open |
| CH-04 | Chief streaming | Live answer, markdown, code, tables, images/video, stop/retry/failure, outbox | `ChiefLive.swift`, `ChiefWire.swift`, `ChiefSendOutbox.swift` | Open |
| CH-05 | Chief questions/consent | AI consent/provider selection, permission/question cards, slash skills, plan and quick actions | `ChiefAIConsent.swift`, `ChiefQuestions.swift`, `ChiefSlashSkills.swift`, `ChiefPageMenu.swift` | Open |
| CH-06 | Chief computer | Remote Mac screen/control state, unavailable, live video, tool controls | `ChiefComputer.swift`, `ChiefComputerScreen.swift`, `ChiefComputerLiveScreen.swift` | Open |
| CH-07 | Chief media | Attachments, photo bytes, local video, playback and preview, upload/read by hash | `ChiefAttachmentBytes.swift`, `ChiefLocalVideo.swift`, `ChiefDaemonBackend.swift` | Open |
| CH-08 | Cloud chats | Cloud machines, machine detail, connection states, cloud chat list, snapshots, plan | `CloudChatsScreen.swift`, `CloudMachinesScreen.swift`, `CloudMachineDetail.swift` | Open |
| CH-09 | Cloud automations | Automations list/detail, alerts, actions, GitHub connect | `CloudAutomationsScreen.swift`, `CloudAutomationsModel`, `GitHubConnect.swift` | Open |
| CH-10 | Chief voice | Call screen, live call, toolbox, text, mic permission and failure | `ChiefCallScreen.swift`, `ChiefLiveCall.swift`, `ChiefCallToolbox.swift` | Open |

## Feed, artifacts and diff

| ID | Surface / flow | Required states and behavior | Source | Android |
|---|---|---|---|---|
| FE-01 | Feed list | Loading, empty, offline, filters, archive/read marks, pull refresh, pagination | `FeedScreen.swift`, `FeedStore.swift`, `FeedCollection.swift`, `FeedRouting.swift` | Open |
| FE-02 | Feed cards | Agent response, prompt quote, tool/approval/question/error, terminal agent, timestamps, workspace/Mac | `FeedRowCell.swift`, `FeedFoldCell.swift`, `TerminalFeed.swift`, `verify/terminal-feed-parity.md` | Open |
| FE-03 | Feed interactions | Swipe actions, reply reveal/composer, answer actions, jump/new pill, row menus, send-time reveal | `FeedSwipe.swift`, `FeedReplyReveal.swift`, `FeedOpenTabs.swift`, `FeedNewPillUITests.swift` | Open |
| AR-01 | Artifacts browser | Files list/grid, filters, loading/error/unavailable, thumbnails, multi-file pager | `ArtifactsBrowser.swift`, `ArtifactModel.swift`, `ArtifactFilter` | Open |
| AR-02 | File preview | Text/code/image/video, syntax highlight, copy/share, zoom/pan/dismiss, local cache cleanup | `FilePreview.swift`, `ArtifactPreview.swift`, `PreviewStorage.swift`, `SyntaxHighlighter.swift` | Open |
| AR-03 | Uploads | Attachment strip, progress, cancel/failure/retry, SHA-256 persistence and size limits | `AttachmentUploadOverlay.swift`, `AttachmentUploads.swift`, `ChiefAttachmentBytes.swift` | Open |
| DI-01 | Diff viewer | File list, unified/split, add/delete/hunk rows, folder headers, viewed state, navigation | `DiffViewer.swift`, `DiffFileScreen.swift`, `DiffModel.swift`, `DiffNavigation.swift` | Open |

## Browser, simulator and screen sharing

| ID | Surface / flow | Required states and behavior | Source | Android |
|---|---|---|---|---|
| BR-01 | Native browser | URL/address, navigation/back/forward/reload, sign-in consent, localhost forwarding, file URLs | `NativeBrowserPage.swift`, `BrowserTab.swift`, `LocalhostForwarder.swift`, browser UI tests | Open |
| BR-02 | Native browser gestures | History swipe, pinch zoom, find, keyboard/address row, bottom row tab switching | `BrowserPinchZoomUITests.swift`, `BrowserBottomRow.swift`, `StreamedBrowserFind.swift` | Open |
| BR-03 | Streamed browser | WebRTC/Annex-B video, remote input, keys, find, directory, localhost gate, stall/error/reconnect | `StreamedBrowserPage.swift`, `StreamedBrowserModel.swift`, `RemoteBrowserWire.swift`, `BrowserVideoDecoder.swift` | Open |
| BR-04 | Cloud desktop | Streamed cloud desktop, orientation/layout, connect/error/retry | `StreamedCloudDesktop.swift` | Open |
| SI-01 | Streamed simulator | Remote simulator frames/input, orientation, unavailable/connecting, page gestures | `StreamedSimulatorPage.swift`, `ScreenSharingOrientation.swift` | Open |
| SH-01 | Screen sharing | Mac discovery, link root, viewer, orientation, latency, unavailable/connecting | `ScreenSharingPage.swift`, `ScreenSharingViewer.swift`, `ScreenSharingService.swift` | Open |
| SH-02 | Screen sharing controls | Start/stop, orientation, pointer/touch forwarding, page navigation, refusal and retry | `ScreenSharingLinkRoot.swift`, `ScreenSharingPreferences.swift`, `ScreenSharingUnavailableUITests.swift` | Open |

## Settings and account

| ID | Surface / flow | Required states and behavior | Source | Android |
|---|---|---|---|---|
| SE-01 | Settings root | Grouped rows, scroll, tiles, version, account, sign-out/delete | `SettingsScreen.swift`, `SettingsPages.swift`, `SettingsSectionPages.swift` | Open |
| SE-02 | Account | Identity, plan, sign out, delete account, confirmation/errors | `AccountPage.swift`, `AccountDeletionCheck.swift`, `SignOutRow.swift` | Open |
| SE-03 | Appearance | Light/dark/system, accent palette, chat look, Mac theme, large text/reduce motion | `AppearancePage.swift`, `AppearanceCards.swift`, `AccentColorPage.swift`, `ChatLook.swift` | Open |
| SE-04 | Browser | Default open behavior, sign-in/consent and native/streamed browser preferences | `BrowserSettingsPage.swift`, `BrowserOpenDefault.swift` | Open |
| SE-05 | Terminal | Theme, font, size policy/Fit to Phone, key bar/custom keys, predictive echo | `TerminalSizingPages.swift`, `TerminalHostTheme.swift`, `HostSizePolicyModel.swift` | Open |
| SE-06 | Devices/connections | Paired devices, Mac links, transport, WireGuard/Tailscale status, reconnect/remove | `DevicesPage.swift`, `ConnectionSettings.swift`, `LinkReportSection.swift`, `TailscaleStatus.swift` | Open |
| SE-07 | Chief/calls | Providers, consent, model, call preferences, voice mode | `ChiefCallsPage.swift`, `ChiefAIConsent.swift`, `VoiceCallPreferences.swift` | Open |
| SE-08 | Folder access | Mac folder browser/trust, access refusal, retry | `FolderAccessPage.swift`, `MacFolderAccess.swift`, `MacFolderBrowsing.swift` | Open |
| SE-09 | Developer/internal | Switch catalog, mock, stress/perf, debug routes, event inspector, diagnostics | `DevSwitchesPage.swift`, `InternalSettingsPage.swift`, `PerfPage.swift`, `EventInspectorScreen.swift` | Open |
| SE-10 | Help/about | Help, acknowledgements, diagnostics share, privacy/support links | `HelpPage.swift`, `AboutPage.swift`, `AcknowledgementsPage.swift`, `DiagnosticsSharingRow.swift` | Open |
| SE-11 | Billing | Plan/subscriptions when gate enabled, hidden when disabled, purchase/restore/error | `ManageSubscriptions.swift`, `BillingGate.swift`, `BillingDemo.swift` | Open |

## Shared model, protocol and persistence parity

| ID | Shared concern | Required contract | Source | Android |
|---|---|---|---|---|
| RU-01 | Rust link | Framed channel mux, request/reply/events, transport choice, backoff/keepalive, relay/direct, cancellation | `rust/crates/cmux-mobile-link`, `CmuxMobileTransport/*`, `CmuxMobileLinkFFI` | Open |
| RU-02 | Rust host protocol | Protocol v12 JSON lines to daemon/acpmux/terminal, channels, capability/refusal policy | `rust/crates/cmux-mobile-host`, `CmuxMobileLive/Acpmux*`, `DaemonClient.swift` | Open |
| RU-03 | Auth/session | Stack Auth providers, token expiry, refresh, secure persistence, sign out, account switching | `CmuxMobileAuth`, `AccountSignOut.swift`, `DeviceSecretStore.swift` | Open |
| RU-04 | Domain model | Team, Mac, Workspace, tabs/panes, agents, FeedEvent, Chief, artifact, diff, settings | `CmuxMobileModel/*`, `Workspace*.swift`, `Agent*.swift`, `FeedEvent.swift` | Open |
| RU-05 | Parsing/serialization | JSONValue, ACP, Chief wire, daemon events, markdown stream, ANSI/terminal frames, Annex-B | `JSONValueDecoding.swift`, `ACPModel.swift`, `ChiefWire.swift`, `MarkdownStreamParse.swift`, `AnnexB.swift` | Open |
| RU-06 | Sync and caching | Workspace delta/snapshot, chat paging/prefetch, Feed read marks, Chief history, artifact previews, offline restore | `WorkspaceSync.swift`, `ChatPagePrefetcher.swift`, `FeedReadMarks.swift`, `ChiefHistorySync.swift`, `PreviewStorage.swift` | Open |
| RU-07 | Telemetry | latency/link/usage/resource/launch/exit/connection windows and privacy bounds | `contract/telemetry/*.json`, `LinkEventTelemetry.swift`, `SessionTimelinePage.swift` | Open |
| RU-08 | Notifications | APNs/FCM payload compatibility, encrypted push, reply actions, approval routing, mutes | `CmuxMobileNotifications/*`, `NotificationService.swift`, `PushReply.swift` | Open |
| RU-09 | Terminal engine | Ghostty model integration, resize/projection/hybrid frames, scrollback and selection | `CmuxMobileTerminal/*`, `rust/crates/cmux-terminal-projection` where present | Open |
| RU-10 | Secure storage | Keychain-equivalent Android Keystore, device identity, installation IDs, pairing keys, attachment cache | `DeviceIdentity.swift`, `DeviceSecretStore.swift`, `PushKeys.swift`, `ChiefAttachmentBytes.swift` | Open |

## Gesture and accessibility parity checklist

The Android implementation must cover these ownership rules from `design/gesture-matrix.md` and
`design/SPEC.md`.

| Gesture family | Required behaviors | iOS reference | Android |
|---|---|---|---|
| Edge back | Leading-edge back only; mid-screen horizontal content remains content-owned; cancellation preserves input state | `EdgeBackSwipe.swift`, `WorkspaceBackSwipe.swift` | Open |
| Page swipe | Fling/threshold/rubber-band between tabs; strip follows; keyboard lowers only on landing; VoiceOver scroll action | `WorkspaceTabsSource+ContentPaging.swift` | Open |
| Team drawer | Edge opens drawer; message reply wins mid-screen; text editor wins; leftward send times stay | `TeamDrawerSwipe.swift`, `SidebarContainer.swift` | Open |
| Scroll ownership | Code/table/output scroll before page; at edge page can take drag; sheet lists scroll before dismissal | `gesture-matrix.md` rows 5, 17, 49, 51 | Open |
| Long press/selection | In-place text selection for chat, Chief, terminal; menu actions copy/look-up/share; no row lift | `TranscriptZoomHold.swift`, `InPlaceTextSelection.swift` | Open |
| Pinch/zoom | Browser, tab grid, artifact image/code zoom ownership without stealing page swipe | `BrowserPinchZoomUITests.swift`, `ZoomGeometry.swift` | Open |
| Swipe actions | Feed rows, workspace rows, tab cards; controls win over row open | `FeedSwipe.swift`, `RowSwipeActions.swift`, `WorkspaceRowActions.swift` | Open |
| Pull refresh | Workspaces, Feed, settings only from top; haptic and updating toast | `ListPullToRefresh.swift`, `FeedScreen.swift` | Open |
| Keyboard | Composer pin/grow/scroll, interactive dismissal, IME/predictive echo, terminal key row | `ChatKeyboardDock.swift`, `ComposerKeyboardPinUITests.swift` | Open |
| Accessibility | Labels, dynamic type, reduce motion/transparency, VoiceOver tab paging, contrast, focus order | `SPEC.md` sections 2, 8; `UIStateCapture.swift` | Open |

## Variant matrix required for final evidence

Every row above must be captured in these permutations where applicable: iOS and Android,
dark and light, phone compact and wide/folded layout, signed-in and signed-out, online/
reconnecting/offline, empty/loading/error/loaded, keyboard hidden/visible, small and large
Dynamic Type, reduce motion on/off, and portrait/landscape. Terminal/browser/screen-sharing
rows additionally require narrow/wide content, direct/relay transport, and permission/refusal.
The final report must link screenshots and screen-recorded clips for each permutation and
show a green result per row.
