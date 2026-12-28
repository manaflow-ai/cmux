# cmux-next iOS → Android parity matrix

This is the source-of-truth inventory for the Android clone. Every row is an acceptance
contract. Android must implement the same user-visible screen, state transitions, transport
semantics, and gestures. `Source` points to the iOS implementation that defines behavior.
A green row needs passing Android tests, paired screenshots and recordings of interactions.
Sources name files under `cmux-next-ios/CmuxMobileKit/Sources/` or `cmux-next-ios/`,
or under the named shared package or crate. See the [verification guide](../../cmux-next-android/parity/README.md).

## Status vocabulary

- **Green** means Android and iOS behavior are verified equivalent.
- **In progress** means Android code exists but comparison evidence is incomplete.
- **Open** means Android work or evidence is still required.
- Mac-only hardware/chrome is intentionally excluded from Android UI, but its paired-phone
  protocol behavior remains required.

## Launch, identity, onboarding and shell

| ID | Surface / flow | Required states and behavior | Source | Android |
|---|---|---|---|---|
| LA-01 | Launch handoff | Launch mark, cut/fade into restored destination, reduce-motion behavior, stale preview cleanup | `CmuxMobileShell/RootView.swift`, `CmuxMobileShell/LaunchBandMeter.swift`, `CmuxMobileArtifacts/ManagedPreviewFile.swift` | In progress |
| LA-02 | Auth resolution | Loading, signed-out, signed-in, expired token, network failure, restored account | `CmuxMobileAuth/CmuxMobileAuthModel.swift`, `CmuxMobileModel/AccessTokenExpiry.swift` | In progress |
| LA-03 | Welcome | Intro animation, dark/light, email sheet, error, initial-email deep link, CTA | `CmuxMobileOnboarding/Welcome.swift`, `CmuxMobileOnboarding/WelcomeGlide.swift`, `CmuxMobileOnboarding/EmailSignIn.swift` | In progress |
| LA-04 | Sign-in methods | Apple, Google, GitHub, email code, resend, invalid/expired code, cancel | `CmuxMobileOnboarding/EmailSignIn.swift`, `CmuxMobileOnboarding/EmailCodeEntry.swift`, `CmuxMobileOnboarding/SignInMethodGlyph.swift` | In progress |
| LA-05 | First-run setup | Personal/team choice, team create, existing team select, no Macs, never paired, approval states, retry, sign out | `CmuxMobileOnboarding/Setup.swift`, `CmuxMobileOnboarding/FirstRun.swift`, `CmuxMobileOnboarding/PairMacCallToAction.swift` | In progress |
| LA-06 | Permission onboarding | Local network, notifications, camera, microphone, Photos, Face ID, denied and later retry | `CmuxMobileOnboarding/PermissionsOnboardingPage.swift`, `CmuxMobileOnboarding/PermissionsOnboardingModel.swift`, `CmuxMobileOnboarding/LocalNetworkPrompt.swift` | In progress |
| LA-07 | Pair Mac | Same-account discovery, Mac approval, connected/declined/unavailable. Separate QR scan for ten-character machine invites, invalid or expired invites | `CmuxMobileOnboarding/PairMacCallToAction.swift`, `CmuxMobileSettings/PairCodeScanner.swift`, `CmuxMobileModel/MachineInvite.swift`, `CmuxMobileLive/LinkPairing.swift` | In progress |
| LA-08 | Root tabs | Chief, Workspaces, optional Feed gate, Settings, separate Search action, badges, tab re-tap pops stack | `CmuxMobileShell/ShellModel.swift`, `CmuxMobileShell/Screens.swift`, `CmuxMobileShell/ShellTabs.swift`, `CmuxMobileShell/TabBadges.swift` | In progress |
| LA-09 | Teams sidebar | Drawer open/close by button and swipe, team list, selected team, create team, invite, settings/account footer, scrim | `CmuxMobileShell/SidebarContainer.swift`, `CmuxMobileShell/TeamSidebar.swift`, `CmuxMobileDesign/TeamDrawerSwipe.swift` | In progress |
| LA-10 | Deep links | `cmux-dev://switch`, pair URLs, notification routes, open workspace/tab/chat, cold and warm launch | `CmuxMobileShell/OpenedURL.swift`, `CmuxMobileShell/ShellModel+Navigation.swift`, `UITests/DeepLinkUITests.swift` | In progress |
| LA-11 | App lock and lifecycle | Face ID lock, foreground/background, push headless session, scene restoration, credential-free relaunch | `CmuxMobileShell/AppLock.swift`, `CmuxMobileShell/RootView.swift`, `CmuxMobileShell/PushReplies.swift` | In progress |
| LA-12 | Incoming shares | One or more photos, videos and files, text or a link, destination picker, editable message, offline queue, retry and account changes | `ShareExtension/ShareViewController.swift`, `CmuxMobileShareUI/ShareSheetView.swift`, `CmuxMobileShell/ShareDeliveries.swift` | Open |

## Workspaces, tabs and navigation

| ID | Surface / flow | Required states and behavior | Source | Android |
|---|---|---|---|---|
| WS-01 | Workspace list | Loading, starting or restoring the Mac, loaded, empty, offline reasons, reconnecting, updating, errors and retry, notice when closed on the Mac | `CmuxMobileWorkspaces/WorkspacesList.swift`, `CmuxMobileWorkspaces/WorkspacesListPages.swift`, `CmuxMobileWorkspaces/OfflineMacEmptyState.swift`, `CmuxMobileWorkspaces/WorkspacesList+MacStarting.swift`, `CmuxMobileModel/MacOfflineCopy.swift`, `UITests/MacOfflineReasonsUITests.swift`, `UITests/MacStartingUITests.swift` | In progress |
| WS-02 | Mac filter | One Mac, many Macs, selected Mac remembered per team, disconnected Mac, all allowed filter behavior | `CmuxMobileWorkspaces/MacFilter.swift`, `CmuxMobileLive/LiveWorkspaceArrangement.swift` | In progress |
| WS-03 | Workspace rows | Name, icon, groups, collapse/expand, unread/attention, swipe actions, menus, search | `CmuxMobileWorkspaces/WorkspacesList.swift`, `CmuxMobileWorkspaces/WorkspaceListGrouping.swift`, `CmuxMobileWorkspaces/WorkspacesListMenus.swift`, `CmuxMobileModel/WorkspaceGroupFolds.swift` | In progress |
| WS-04 | Workspace lifecycle | Create, duplicate, rename, delete, close, folder trust, start a paired Mac, wait for confirmation, refusal, rate limit, unreachable Mac, reconnect | `CmuxMobileLive/LiveWorkspaceCreation.swift`, `CmuxMobileLive/LiveWorkspaceDuplicate.swift`, `CmuxMobileModel/WorkspaceCreation.swift`, `CmuxMobileShell/ShellModel+FolderTrust.swift`, `CmuxMobileLive/MacWake.swift` | In progress |
| WS-05 | Workspace container | Compact push stack, wide split detail, fold/unfold preservation, list-hidden/list-shown, close/back | `CmuxMobileShell/Screens.swift`, `CmuxMobileWorkspaces/WorkspacePages.swift`, `CmuxMobileWorkspaces/WorkspacesLaunchState.swift` | In progress |
| WS-06 | Tab overview | Grid and cards, scroll, reorder, close swipe, long press menu, selected card, group chip and Mac screen label for multiple screens, empty and new tab | `Packages/iOS/CmuxTabsKit`, `CmuxMobileWorkspaces/TabMoveAndGroupSheets.swift`, `CmuxMobileWorkspaces/WorkspaceTabsSource+ContentPaging.swift`, `CmuxMobileWorkspaces/WorkspaceTabCard.swift`, `CmuxMobileWorkspaces/TabGroupChip.swift`, `CmuxMobileModel/MacScreens.swift` | In progress |
| WS-07 | Tab strip | Tab chips, badges, history, plus always available, active indicator, drag/reorder, hidden/visible bar | `CmuxMobileWorkspaces/NativeBrowserTabs.swift`, `CmuxMobileShell/TabHistoryDemoRoot.swift`, `CmuxMobileShell/TabBarVisibility.swift`, `UITests/PagedTabStripUITests.swift` | In progress |
| WS-08 | Tab kinds | New tab, terminal, agent chat, native browser, streamed browser, streamed simulator, screen sharing, terminal chat | `CmuxMobileWorkspaces/WorkspaceTabsSource.swift`, `CmuxMobileWorkspaces/WorkspaceTabPage.swift`, `CmuxMobileWorkspaces/TerminalTabContent.swift`, `CmuxMobileWorkspaces/NativeBrowserPage.swift` | In progress |
| WS-09 | Content paging | Horizontal page swipe threshold/fling/rubber-band, keyboard rule, VoiceOver tab paging, developer switch off | `CmuxMobileWorkspaces/WorkspaceTabsSource+ContentPaging.swift`, `UITests/ContentPagingUITests.swift`, `CmuxMobileDesign/EdgeBackSwipe.swift` | In progress |
| WS-10 | Back navigation | Leading 20pt edge pop, mid-screen content owns gesture, cancelled swipe preserves keyboard/dock/scroll | `CmuxMobileWorkspaces/WorkspaceBackSwipe.swift`, `CmuxMobileDesign/EdgeBackSwipe.swift`, `UITests/WorkspaceEdgeBackSwipeUITests.swift` | In progress |
| WS-11 | New tab | Empty state, address/agent picker, default agent, unavailable/refused, plus action | `CmuxMobileWorkspaces/WorkspaceTabsSource+NewTabNow.swift`, `CmuxMobileShell/NewTabLiveProbe.swift`, `CmuxMobileAgentChat/NewChatPicker.swift`, `CmuxMobileModel/AgentNewChatChoices.swift` | In progress |
| WS-12 | Panes | Split/strip panes, pane focus, resize, close, pane toolbar and page menu | `CmuxMobileWorkspaces/PanesScreen.swift`, `CmuxMobileWorkspaces/WorkspaceTabsSource+Panes.swift`, `UITests/StripPanesMatrixUITests.swift` | In progress |
| WS-13 | Workspace compose | New workspace button, glyph/icon picker, disabled/dimmed, team colors, keyboard behavior | `CmuxMobileWorkspaces/WorkspaceComposeButton.swift`, `CmuxMobileWorkspaces/WorkspaceIconPicker.swift`, `CmuxMobileWorkspaces/ComposeGlyphs.swift` | In progress |
| WS-14 | Grouping | Group create/rename/move/collapse, empty folded group, group page, drag semantics | `CmuxMobileWorkspaces/TabGroupPage.swift`, `CmuxMobileWorkspaces/WorkspaceTabsSource+GroupsScreens.swift`, `UITests/EmptyGroupFoldUITests.swift` | In progress |

## Terminal

| ID | Surface / flow | Required states and behavior | Source | Android |
|---|---|---|---|---|
| TE-01 | Terminal attach | Attach/new session, reconnect, closed-under-you, stale/remote session, permission/refusal | `CmuxMobileLive/DaemonTerminalSession.swift`, `CmuxMobileLive/DaemonTerminalEvents.swift` | In progress |
| TE-02 | Ghostty rendering | ANSI/UTF-8, colors/theme, cursor, selection, links, scrollback, alternate screen, wide grid | `CmuxMobileShell/GhosttyTerminalTabContent.swift`, `CmuxMobileLive/TerminalFeed.swift`, `CmuxMobileLive/TerminalOutputLane.swift`, `CmuxMobileModel/TerminalSizing.swift` | In progress |
| TE-03 | Terminal input | Key events, selected third-party IME, paste, interrupt, Return, composing text, predictive echo, typing while streaming | `CmuxMobileTerminal/`, `UITests/TerminalPasteKeyUITests.swift`, `UITests/TerminalTypingWhileStreamingUITests.swift`, `UITests/TerminalComposerEmptyReturnUITests.swift` | In progress |
| TE-04 | Composer | Empty/typed, multiline growth, scroll draft, send/stop, keyboard pin, attachments, plus menu, mic/voice | `CmuxMobileTerminal/Composer/TerminalComposer.swift`, `UITests/TerminalComposerDockUITests.swift`, `CmuxMobileAgentChat/ChatComposer.swift`, `CmuxMobileDesign/ComposerReturnPolicy.swift`, `UITests/TerminalComposerAlwaysUITests.swift`, `UITests/TerminalComposerBarUITests.swift` | In progress |
| TE-05 | Key bar | Custom keys, horizontal scroll, edge fades, customize editor, row height, keyboard toggle | `CmuxMobileTerminal/KeyBar/KeyBarLayout.swift`, `UITests/KeyBarCustomizeUITests.swift`, `UITests/TerminalKeyRowEdgesUITests.swift` | In progress |
| TE-06 | Joystick and controls | TUI joystick, seven cursor knob looks, bloom on touch, arrow/escape/tab/control keys, keyboard toggle, toolbar sizing | `CmuxMobileTerminal/KeyBar/Joystick.swift`, `CmuxMobileTerminal/KeyBar/JoystickLook.swift`, `UITests/GridControls.swift`, `UITests/TerminalTUITabCaptureUITests.swift` | In progress |
| TE-07 | Terminal sizing | Fit to phone, Mac grid, narrow/wide grid, resize demo, policies and persisted choice | `CmuxMobileLive/HostSizePolicyChannel.swift`, `CmuxMobileSettings/TerminalSizingPages.swift`, `design/terminal-fit-to-phone.md` | In progress |
| TE-08 | Find and links | Find with case, whole words and regex, selection, link notice and opening, tap any word of an OSC 8 label and ignore prose, scroll to match, Files and Links sheet at both heights, empty and filtered content | `CmuxMobileLive/TerminalLinkCheck.swift`, `CmuxMobileTerminal/Ghostty/TerminalSurfaceView+TapLink.swift`, `CmuxMobileTerminal/Composer/TerminalFindRow.swift`, `CmuxMobileTerminal/Screen/TerminalFindController.swift`, `CmuxMobileTerminal/Session/TerminalFindResults.swift`, `UITests/TerminalLinkSelectionUITests.swift`, `UITests/FilesLinksChipClipUITests.swift` | In progress |
| TE-09 | Terminal tabs | Tab dock, switch, close guard, history, keyboard persistence, chat face/relaunch | `UITests/TerminalTabDockUITests.swift`, `UITests/TerminalChatFaceRelaunchUITests.swift`, `UITests/TerminalOriginalResetUITests.swift` | In progress |
| TE-10 | Terminal agent Feed | Finished/failed/approval/question cards, prompt/answer text, reply to terminal, sending/error status | `CmuxMobileLive/TerminalFeed.swift`, `CmuxMobileLive/TerminalQuestion.swift`, `CmuxMobileLive/AgentCLIHybridFrame.swift`, `verify/terminal-feed-parity.md` | In progress |
| TE-11 | Terminal protocol | daemon events, terminal byte stream, resize claims, projection, hybrid cell frames, scrollback window | `CmuxMobileLive/DaemonTerminalEvents.swift`, `CmuxMobileLive/AgentCLIHybridFrame.swift`, `design/terminal-fit-to-phone.md`, `rust/crates` | In progress |

## Agent chat and transcript

| ID | Surface / flow | Required states and behavior | Source | Android |
|---|---|---|---|---|
| AC-01 | Agent chat list | Workspaces grouped chats, empty/loading/error, search, new chat, status and unread | `CmuxMobileWorkspaces/AgentChatsScreen.swift`, `CmuxMobileAgentChat/AgentSessionDirectory.swift` | In progress |
| AC-02 | Agent picker | Distinct agents with marks and More Agents, separate model and effort pickers, configuration, unavailable choices, empty tab, remember last picks | `CmuxMobileAgentChat/NewChatPicker.swift`, `CmuxMobileAgentChat/AgentPickerList.swift`, `CmuxMobileModel/AgentNewChatChoices.swift`, `CmuxMobileModel/AgentCatalog.swift` | In progress |
| AC-03 | Transcript | User/assistant turns, streaming, markdown, tables, code, links, images, video, notices | `CmuxMobileAgentChat/AgentChatScreen.swift`, `CmuxMobileAgentChat/ChatTranscriptRows.swift`, `CmuxMobileAgentChat/TurnDisplay.swift`, `CmuxMobileMarkdown/MarkdownView.swift` | In progress |
| AC-04 | Tool calls | Read/edit/write/bash/search/web/task/todo/MCP rows, expanded/collapsed, output cut, images, failure | `CmuxMobileAgentChat/ToolViews.swift`, `CmuxMobileAgentChat/MacToolRun.swift`, `CmuxMobileAgentChat/ToolOutputCut.swift`, `UITests/AgentToolOutputParityUITests.swift` | In progress |
| AC-05 | Approval and questions | Permission card, allow/deny, question options, free text, Face ID/push, answered summary | `CmuxMobileAgentChat/AgentIncoming.swift`, `CmuxMobileAgentChat/ChatPolishModel.swift`, `CmuxMobileAgentChat/NextStepAsk.swift`, `CmuxMobileAgentChat/QuestionDrafts.swift` | In progress |
| AC-06 | Composer | Draft, send in place of Stop during a turn, return policy, plus menu, files/photos, plan/permission, agent skills alongside cmux commands on attach and live updates, voice | `CmuxMobileAgentChat/ChatComposer.swift`, `CmuxMobileAgentChat/ChatCommandViews.swift`, `CmuxMobileLive/AcpmuxHub.swift`, `CmuxMobileAgentChat/PlanMode.swift` | In progress |
| AC-07 | Chat navigation | Find bar, jump bottom, scroll-to-top, older pages, prompt-first loading and missing steps within long turns, new-message pill, keyboard dock, interactive dismissal | `CmuxMobileAgentChat/AgentChatFindBar.swift`, `CmuxMobileAgentChat/ChatJumpTop.swift`, `CmuxMobileAgentChat/ChatTranscriptList.swift`, `CmuxMobileAgentChat/ChatKeyboardDock.swift`, `CmuxMobileLive/AcpmuxSessionSource+LongTurn.swift`, `CmuxMobileLive/AcpmuxSessionSource+TurnStart.swift` | In progress |
| AC-08 | Chat actions | Copy, share, retry, more menu, audit copy, reply thread, select text, zoom, link routing | `CmuxMobileAgentChat/ChatNativeRowActions.swift`, `CmuxMobileAgentChat/ChatLinkRouter.swift`, `CmuxMobileAgentChat/TranscriptZoomHold.swift`, `UITests/ReplyThreadUITests.swift` | In progress |
| AC-09 | Agent lifecycle | Start/send-on-send, stop, reconnect, reattach, subagents, compaction, checkpoints, session meters | `CmuxMobileAgentChat/AgentChatStore.swift`, `CmuxMobileModel/AgentChatLauncher.swift`, `CmuxMobileLive/ChatReattachTimeline.swift`, `CmuxMobileAgentChat/Subagents.swift`, `CmuxMobileAgentChat/SessionMeters.swift` | In progress |
| AC-10 | Agent voice | Voice mode, spoken response, recording/transcription state, call bar | `CmuxMobileAgentChat/AgentChatVoiceSource.swift`, `CmuxMobileVoice/AgentVoiceBar.swift`, `CmuxMobileVoice/ChiefVoiceController.swift` | In progress |

## Chief, Home and cloud

| ID | Surface / flow | Required states and behavior | Source | Android |
|---|---|---|---|---|
| CH-01 | Chief tab and Mac directory | Main Chief at root, team drawer, Mac selector, other Chiefs with previews, Conversations submenu with pins first, links, top notices, New Message | `CmuxMobileChief/ChiefHome.swift`, `CmuxMobileChief/MacHome.swift`, `CmuxMobileChief/HomeChiefs.swift`, `CmuxMobileChief/ChiefNotificationPath.swift`, `UITests/ChiefTabUITests.swift` | In progress |
| CH-02 | Chief conversation | Direct transcript, header/service line, send times drawer, typing, reply, quote spacing and accessible thread counts, read/unread | `CmuxMobileChief/ChiefConversationScreen.swift`, `CmuxMobileChief/ChiefSession.swift`, `Packages/iOS/CmuxConversation/Sources/CmuxConversationUI/ConversationRows.swift`, `verify/chief-parity.md` | In progress |
| CH-03 | Chief compose | New Message directory, duplicate names, Chief and agent recipients, invalid or multiple recipients, blank main page, embedded secondary thread, return to root after sending | `CmuxMobileChief/ChiefCompose.swift`, `CmuxMobileChief/HomeNewMessage.swift`, `CmuxMobileChief/HomeNewMessageDirectory.swift` | In progress |
| CH-04 | Chief streaming | Live answer, markdown, code, tables, images/video, stop/retry/failure, outbox | `CmuxMobileChief/ChiefLive.swift`, `CmuxMobileChief/ChiefWire.swift`, `CmuxMobileChief/ChiefSendOutbox.swift` | In progress |
| CH-05 | Chief questions/consent | AI consent and provider selection, plain question prompts in the transcript, ordinary chat replies, no question bar, slash skills, plan and quick actions | `CmuxMobileChief/ChiefAIConsent.swift`, `CmuxMobileChief/ChiefWire.swift`, `CmuxMobileChief/ChiefFailure.swift`, `CmuxMobileChief/ChiefQuestions.swift`, `CmuxMobileChief/ChiefSlashSkills.swift`, `CmuxMobileChief/ChiefPageMenu.swift` | In progress |
| CH-06 | Chief computer | Gated Computer card, asleep, waking, unavailable and view-only video. Mac tools stay scoped to the active Chief | `CmuxMobileChief/ChiefComputer.swift`, `CmuxMobileChief/ChiefComputerCard.swift` | In progress |
| CH-07 | Chief media | Attachments, photo bytes, local video, playback and preview, streaming and seeking large videos, upload/read by hash | `CmuxMobileChief/ChiefAttachmentBytes.swift`, `CmuxMobileChief/ChiefLocalVideo.swift`, `CmuxMobileArtifacts/LinkFileVideoStream.swift`, `CmuxMobileChief/ChiefDaemonBackend.swift` | In progress |
| CH-08 | Cloud chats | Hidden while CloudGate is off. Machines, detail, connection states, cloud chat list, snapshots, plan | `CmuxMobileShell/CloudChatsScreen.swift`, `CmuxMobileChief/CloudMachinesScreen.swift` | In progress |
| CH-09 | Cloud automations | Hidden while CloudGate is off. Automations list and detail, alerts, actions, GitHub connect | `CmuxMobileChief/CloudAutomationsScreen.swift`, `CmuxMobileChief/CloudAutomations.swift`, `CmuxMobileChief/GitHubConnect.swift` | In progress |
| CH-10 | Chief voice | Ready, connecting, listening, speaking, muted, ended, toolbox, text, denied microphone, key, model, usage limit and changed conversation | `CmuxMobileVoice/ChiefCallScreen.swift`, `CmuxMobileVoice/ChiefLiveCall.swift`, `CmuxMobileVoice/ChiefCallToolbox.swift` | In progress |

## Feed, artifacts and diff

| ID | Surface / flow | Required states and behavior | Source | Android |
|---|---|---|---|---|
| FE-01 | Feed list | Loading, empty, offline, filters, archive/read marks, pull refresh, pagination | `CmuxMobileFeed/FeedScreen.swift`, `CmuxMobileFeed/FeedStore.swift`, `CmuxMobileFeed/FeedCollection.swift`, `CmuxMobileFeed/FeedRouting.swift` | In progress |
| FE-02 | Feed cards | Agent response, prompt quote, tool/approval/question/error, terminal agent, timestamps, workspace/Mac | `CmuxMobileFeed/FeedRowCell.swift`, `CmuxMobileFeed/FeedFoldCell.swift`, `CmuxMobileLive/TerminalFeed.swift`, `verify/terminal-feed-parity.md` | In progress |
| FE-03 | Feed interactions | Swipe actions, reply reveal/composer, answer actions, jump/new pill, row menus, send-time reveal | `CmuxMobileFeed/FeedSwipe.swift`, `CmuxMobileFeed/FeedReplyReveal.swift`, `CmuxMobileFeed/FeedOpenTabs.swift`, `UITests/FeedNewPillUITests.swift` | In progress |
| AR-01 | Artifacts browser | Files list/grid, filters, loading/error/unavailable, thumbnails, multi-file pager | `CmuxMobileArtifacts/ArtifactsBrowser.swift`, `CmuxMobileArtifacts/ArtifactModel.swift` | In progress |
| AR-02 | File preview | Text/code/image/video, syntax highlight, copy/share, zoom/pan/dismiss, local cache cleanup | `CmuxMobileArtifacts/FilePreview.swift`, `CmuxMobileArtifacts/ArtifactPreview.swift`, `CmuxMobileArtifacts/PreviewStorage.swift`, `CmuxMobileArtifacts/SyntaxHighlighter.swift` | In progress |
| AR-03 | Uploads | Attachment strip, progress, cancel/failure/retry, SHA-256 persistence and size limits | `CmuxMobileArtifacts/AttachmentUploadOverlay.swift`, `CmuxMobileTransport/AttachmentUploads.swift`, `CmuxMobileChief/ChiefAttachmentBytes.swift` | In progress |
| DI-01 | Diff viewer | File list, unified/split, add/delete/hunk rows, folder headers, viewed state, navigation | `CmuxMobileDiff/DiffViewer.swift`, `CmuxMobileDiff/DiffFileScreen.swift`, `CmuxMobileDiff/DiffModel.swift`, `CmuxMobileDiff/DiffNavigation.swift` | In progress |

## Browser, simulator and screen sharing

| ID | Surface / flow | Required states and behavior | Source | Android |
|---|---|---|---|---|
| BR-01 | Native browser | URL/address, navigation/back/forward/reload, sign-in consent, localhost forwarding, Mac file URLs, linked assets and media ranges | `CmuxMobileWorkspaces/NativeBrowserPage.swift`, `CmuxMobileWorkspaces/BrowserTab.swift`, `CmuxMobileBrowserStream/LocalhostForwarder.swift`, `CmuxMobileWorkspaces/MacFileScheme.swift`, browser UI tests | In progress |
| BR-02 | Native browser gestures | History swipe, pinch zoom, find, keyboard/address row, bottom row tab switching | `UITests/BrowserPinchZoomUITests.swift`, `CmuxMobileWorkspaces/BrowserBottomRow.swift`, `CmuxMobileBrowserStream/StreamedBrowserFind.swift` | In progress |
| BR-03 | Streamed browser | WebRTC/Annex-B video, remote input, keys, find, directory, localhost gate, stall/error/reconnect | `CmuxMobileBrowserStream/StreamedBrowserPage.swift`, `CmuxMobileBrowserStream/StreamedBrowserModel.swift`, `CmuxMobileBrowserStream/RemoteBrowserWire.swift`, `CmuxMobileBrowserStream/BrowserVideoDecoder.swift` | In progress |
| BR-04 | Cloud desktop | Hidden while CloudGate is off. View-only desktop over the paired Mac, orientation, connection, refusal, retry | `CmuxMobileBrowserStream/StreamedCloudDesktop.swift`, `CmuxMobileChief/ChiefComputer.swift`, `CmuxMobileModel/CloudGate.swift` | In progress |
| SI-01 | Streamed simulator | Remote simulator frames/input, orientation, unavailable/connecting, page gestures | `CmuxMobileBrowserStream/StreamedSimulatorPage.swift`, `CmuxMobileScreenSharing/ScreenSharingOrientation.swift` | In progress |
| SH-01 | Screen sharing | Mac discovery, link root, viewer, orientation, latency, unavailable, connecting, locked Mac and sleeping display | `CmuxMobileScreenSharing/ScreenSharingDemo.swift`, `CmuxMobileScreenSharing/ScreenSharingPage.swift`, `CmuxMobileScreenSharing/ScreenSharingViewer.swift`, `CmuxMobileScreenSharing/ScreenSharingService.swift` | In progress |
| SH-02 | Screen sharing controls | Start/stop, orientation, pointer/touch forwarding, page navigation, refusal and retry | `CmuxMobileScreenSharing/ScreenSharingLinkRoot.swift`, `CmuxMobileScreenSharing/ScreenSharingPreferences.swift`, `UITests/ScreenSharingUnavailableUITests.swift` | In progress |

## Settings and account

| ID | Surface / flow | Required states and behavior | Source | Android |
|---|---|---|---|---|
| SE-01 | Settings root | Grouped rows, scroll, tiles, version, account, sign-out/delete | `CmuxMobileSettings/SettingsScreen.swift`, `CmuxMobileSettings/SettingsPages.swift`, `CmuxMobileSettings/SettingsSectionPages.swift` | In progress |
| SE-02 | Account | Identity, plan, sign out, delete account, confirmation/errors | `CmuxMobileSettings/SettingsPages.swift`, `CmuxMobileModel/AccountDeletionCheck.swift`, `CmuxMobileSettings/SignOutRow.swift` | In progress |
| SE-03 | Appearance | Light/dark/system, accent palette, chat look, Mac theme, large text/reduce motion | `CmuxMobileSettings/SettingsSectionPages.swift`, `CmuxMobileSettings/AppearanceCards.swift`, `CmuxMobileSettings/AccentColorPage.swift`, `CmuxMobileDesign/ChatLook.swift` | In progress |
| SE-04 | Browser | Default open behavior, sign-in/consent and native/streamed browser preferences | `CmuxMobileSettings/BrowserSettingsPage.swift`, `CmuxMobileModel/Settings.swift` | In progress |
| SE-05 | Terminal | Theme, font, size policy/Fit to Phone, key bar/custom keys, predictive echo | `CmuxMobileSettings/TerminalSizingPages.swift`, `CmuxMobileDesign/TerminalHostTheme.swift`, `CmuxMobileModel/HostSizePolicyModel.swift` | In progress |
| SE-06 | Devices/connections | Paired devices, Mac links, transport, WireGuard/Tailscale status, reconnect/remove | `CmuxMobileSettings/DevicesPage.swift`, `CmuxMobileSettings/SettingsPages.swift`, `CmuxMobileSettings/LinkReportSection.swift`, `CmuxMobileModel/TailscaleStatus.swift` | In progress |
| SE-07 | Chief/calls | Providers, consent, model, call preferences, voice mode | `CmuxMobileSettings/ChiefCallsPage.swift`, `CmuxMobileChief/ChiefAIConsent.swift`, `CmuxMobileRealtime/VoiceCallPreferences.swift` | In progress |
| SE-08 | Folder access | Mac folder browser and trust, current-folder search, hidden entries, no matches, access refusal, retry | `CmuxMobileSettings/FolderAccessPage.swift`, `CmuxMobileModel/MacFolderAccess.swift`, `CmuxMobileModel/MacFolderBrowsing.swift` | In progress |
| SE-09 | Developer/internal | Switch catalog, mock, stress/perf, debug routes, event inspector, diagnostics | `CmuxMobileSettings/DevSwitchesPage.swift`, `CmuxMobileSettings/InternalSettingsPage.swift`, `CmuxMobileSettings/PerfPage.swift`, `CmuxMobileAgentChat/ChatPolishScreens.swift` | In progress |
| SE-10 | Help/about | Help, acknowledgements, diagnostics share, privacy/support links | `CmuxMobileSettings/HelpPage.swift`, `CmuxMobileSettings/SettingsSectionPages.swift`, `CmuxMobileSettings/SettingsPages.swift` | In progress |
| SE-11 | Billing | Onboarding and Settings plans, hidden when gated off, monthly and annual pricing, purchase, restore, account mismatch, rejected or unverified purchases, server error | `CmuxMobileShell/OnboardingPlansPage.swift`, `CmuxMobileSettings/ManageSubscriptions.swift`, `CmuxMobileModel/BillingGate.swift`, `CmuxMobileShell/BillingDemo.swift` | In progress |

## Shared model, protocol and persistence parity

| ID | Shared concern | Required contract | Source | Android |
|---|---|---|---|---|
| RU-01 | Rust link | Framed channel mux, request/reply/events, transport choice, backoff/keepalive, relay/direct, cancellation | `rust/crates/cmux-mobile-link`, `CmuxMobileTransport/MacLink.swift`, `CmuxMobileLinkFFI` | In progress |
| RU-02 | Rust host protocol | Protocol v12 JSON lines to daemon/acpmux/terminal, channels, capability/refusal policy | `rust/crates/cmux-mobile-host`, `CmuxMobileLive/AcpmuxConnection.swift`, `CmuxMobileTransport/DaemonClient.swift` | In progress |
| RU-03 | Auth/session | Stack Auth providers, token expiry, refresh, secure persistence, sign out, account switching | `CmuxMobileAuth`, `CmuxMobileLive/AccountSignOut.swift`, `CmuxMobileLive/DeviceSecretStore.swift` | In progress |
| RU-04 | Domain model | Team, Mac, Workspace, tabs/panes, agents, FeedEvent, Chief, artifact, diff, settings | `CmuxMobileModel/Workspace.swift`, `CmuxMobileModel/AgentChats.swift`, `CmuxMobileModel/FeedEvent.swift` | In progress |
| RU-05 | Parsing/serialization | JSONValue, ACP, Chief wire, daemon events, markdown stream, ANSI/terminal frames, Annex-B | `CmuxMobileAgentChat/JSONValueDecoding.swift`, `CmuxMobileAgentChat/ACPModel.swift`, `CmuxMobileChief/ChiefWire.swift`, `CmuxMobileMarkdown/MarkdownStreamParse.swift`, `CmuxMobileBrowserStream/AnnexB.swift` | In progress |
| RU-06 | Sync and caching | Workspace delta/snapshot, chat paging/prefetch, Feed read marks, Chief history, artifact previews, offline restore | `CmuxMobileLive/WorkspaceSync.swift`, `CmuxMobileLive/ChatPagePrefetcher.swift`, `CmuxMobileFeed/FeedReadMarks.swift`, `CmuxMobileChief/ChiefHistorySync.swift`, `CmuxMobileArtifacts/PreviewStorage.swift` | In progress |
| RU-07 | Telemetry | latency/link/usage/resource/launch/exit/connection windows and privacy bounds | `contract/telemetry/link_event.json`, `CmuxMobileLive/LinkEventTelemetry.swift`, `CmuxMobileSettings/SessionTimelinePage.swift` | In progress |
| RU-08 | Notifications | APNs/FCM payload compatibility, encrypted push, reply actions, approval routing, mutes | `CmuxMobileNotifications/PushTrustGate.swift`, `NotificationService/NotificationService.swift`, `CmuxMobileNotifications/PushReply.swift` | In progress |
| RU-09 | Terminal engine | Ghostty model integration, resize/projection/hybrid frames, scrollback and selection | `CmuxMobileTerminal/Ghostty`, `cmux-tui/crates/cmux-terminal-projection` | In progress |
| RU-10 | Secure storage | Keychain-equivalent Android Keystore, device identity, installation IDs, pairing keys, attachment cache | `CmuxMobileLive/DeviceIdentity.swift`, `CmuxMobileLive/DeviceSecretStore.swift`, `CmuxMobileNotifications/PushKeys.swift`, `CmuxMobileChief/ChiefAttachmentBytes.swift` | In progress |

## Gesture and accessibility parity checklist

The Android implementation must cover these ownership rules from `design/gesture-matrix.md` and
`design/SPEC.md`.

| ID | Gesture family | Required behaviors | iOS reference | Android |
|---|---|---|---|---|
| GE-01 | Edge back | Swipe back from the leading edge. Horizontal content owns drags that start mid-screen. Cancelling preserves input state. | `CmuxMobileDesign/EdgeBackSwipe.swift`, `CmuxMobileWorkspaces/WorkspaceBackSwipe.swift` | In progress |
| GE-02 | Page swipe | Match tab paging speed, distance thresholds and edge resistance. The strip tracks the drag. Lower the keyboard on landing and support accessibility scroll actions. | `CmuxMobileWorkspaces/WorkspaceTabsSource+ContentPaging.swift` | In progress |
| GE-03 | Team drawer | Open from the edge. Preserve mid-screen replies, editor gestures and leftward swipes to show send times. | `CmuxMobileDesign/TeamDrawerSwipe.swift`, `CmuxMobileShell/SidebarContainer.swift` | In progress |
| GE-04 | Scroll ownership | Code, tables and output scroll to their edge before the page takes the drag. Sheet lists scroll before dismissal. | `design/gesture-matrix.md` rows 5, 17, 49, 51 | In progress |
| GE-05 | Long press/selection | Select text in chat, Chief and terminal without lifting the row. Offer Copy, Look Up and Share. | `CmuxMobileAgentChat/TranscriptZoomHold.swift`, `CmuxMobileDesign/InPlaceTextSelection.swift` | In progress |
| GE-06 | Pinch/zoom | Browser, tab grid, artifact image/code zoom ownership without stealing page swipe | `UITests/BrowserPinchZoomUITests.swift`, `CmuxMobileArtifacts/ZoomGeometry.swift` | In progress |
| GE-07 | Swipe actions | Swipe Feed rows, workspace rows and tab cards. Tapping an exposed control runs the action without opening the row. | `CmuxMobileFeed/FeedSwipe.swift`, `CmuxMobileDesign/RowSwipeActions.swift`, `CmuxMobileModel/WorkspaceRowActions.swift` | In progress |
| GE-08 | Pull refresh | Refresh Workspaces, Feed and Settings only from the top, with haptic feedback and an updating toast. | `CmuxMobileDesign/ListPullToRefresh.swift`, `CmuxMobileFeed/FeedScreen.swift` | In progress |
| GE-09 | Keyboard | Composer pin/grow/scroll, interactive dismissal, IME/predictive echo, terminal key row | `CmuxMobileAgentChat/ChatKeyboardDock.swift`, `UITests/ComposerKeyboardPinUITests.swift` | In progress |
| GE-10 | Accessibility | Labels, dynamic type, reduce motion/transparency, VoiceOver tab paging, contrast, focus order | `design/SPEC.md` sections 2, 15 and 16, `UITests/UIStateCapture.swift` | In progress |

## Variant matrix required for final evidence

Capture every applicable combination for each contract. Cover iOS and Android,
dark and light, phone compact and wide/folded layout, signed-in and signed-out, online/
reconnecting/offline, empty/loading/error/loaded, keyboard hidden/visible, small and large
Dynamic Type, reduce motion on/off, and portrait/landscape. Terminal/browser/screen-sharing
rows additionally require narrow/wide content, direct/relay transport, and permission/refusal.
The final report must show paired screenshots for each state and screen recordings of
interactions. A recorded walk can cover several steps using separate time ranges.

## Capture routes

The [capture plan](../../cmux-next-android/parity/scenes.json) lists distinct Android demo states.
Use `loading` for the launch mark. Capture terminal themes independently of app appearance.
The `workspaces-offline-*` routes cover kept rows, the single-Mac fallback, reported reasons
and start attempts. The `group` route shows the Mac screen and group labels on overview cards.

When launch arguments share one handler and produce the same state, capture the named route once.

- `terminal-loading` covers `terminal-connecting`. `terminal-disconnected` covers `terminal-offline`.
- `terminal-alt` covers `terminal-htop`. `terminal-long` covers `terminal-scrollback`.
- `chief-call-failure` covers `chief-call-error`. `chief-computer` covers `chief-computer-live`.
- `chief` covers `home`. The `chief-home` gallery scenes retain the earlier grid for review. `appearance` covers `settings-appearance`.
- `setup` covers `setup-terminal`. `email` covers `signin`. `onboarding-plans` covers `onboarding-plans-free`.

## FlowSuite coverage

The IDs come from [FlowSuite](../../cmux-next-ios/FlowSuite/README.md), including
`flows.json` and the individual files in `flows/`. Each ID maps to its main contract.
Space-separated test names identify related Android assertions. A test may cover
only part of a flow. A link cannot establish that the flow passed. **Missing** means no Android
test has been linked. The verification guide describes how to record results.
For platform-specific build flows, the Android equivalent is a build or test of
the corresponding shared functionality. The Android performance recording test
checks numeric samples. The iOS flow also requires main-thread hold stacks.
The toolbar build row links the Android geometry check. Its iOS 18 build still requires a separate Xcode result.
Chief return checks cover lifecycle and snapshot continuity. A link interruption during the gesture needs device proof.
The Android timeline currently captures local demo counters. Live link telemetry
also needs verification. The guarded Cloud surfaces use isolated demo states.
Production comparisons must also show that the gate hides their entry points.

Several comparisons still need more than the linked tests cover.

- Slash tests cover command updates, session filtering and selection. Verify that agent skills and cmux commands appear together on attach and after live updates.
- Picker tests exercise switching agents and applying model and effort choices. Separate pickers, one entry per agent with its mark, More Agents and replacing Stop with Send while drafting during a turn still need coverage.
- Terminal tests check OSC 8 metadata and selection, plus a tap on a printed URL. Verify that tapping each word of a multiword OSC 8 label opens its destination and tapping adjacent prose opens nothing.
- Long turns reconstruct from successive pages. Fetching the prompt before the missing middle, loading the middle inside the fold, reconnecting mid-read and meeting the iOS latency targets remain open.
- The Android browser reads a single UTF-8 document up to 24 MiB. The Mac file corpus also covers larger documents, other encodings, linked resources and range reads.
- Terminal tests exercise composition and committed text. A device with a third-party keyboard selected still needs to confirm that tapping the grid retains that keyboard.
- Chief resumes interrupted attachment downloads and plays complete files. Playback and seeking before download completion for videos above 4 MiB remain open.
- Android has a workspace launch menu. The iOS inline task composer also preserves its draft on refusal and opens the newly created workspace. Verify menu stability while agents update.
- Android can share files out. Receiving items from the system share sheet, choosing Chief, an agent or a terminal, and retrying delivery for the correct account remain open.

| iOS flow | Contract | Android tests |
|---|---|---|
| `adaptive-workspaces` | WS-05 | `WorkspacePresentationTest#foldUnfoldPreservesDetailAndNeverHidesBothColumns` |
| `agent-card-picture-matches-live` | WS-06 | `WorkspaceTabsOverviewDeviceTest#agentPicturesUseTheLiveTranscriptWidthInBothThemes` |
| `agent-chat-skill-commands` | AC-06 | `AgentRecordsTest#slashCommandsNormalizeNamesAndOnlyNamedClaudeCommandsWaitForTheirOwnTurn AgentComposerTest#suggestionsBelongToTheCurrentSession AgentComposerDeviceTest#largeTextSlashIsSelectable` |
| `agent-chat-slash-ax5` | AC-06 | `AgentComposerDeviceTest#largeTextSlashIsSelectable` |
| `agent-chats-live-neighbours-no-defaults-loop` | WS-12 | `WorkspaceTabsPanesTest#neighbourChatsInOnePaneDoNotWriteLayoutDuringMeasurement` |
| `agent-chats-status-line-header` | AC-01 | `AgentDirectoryDeviceTest#statusLineBelowSearchKeepsRoundedRows` |
| `agent-empty-tab-picker` | AC-02 | `AgentDirectoryDeviceTest#emptyTabAppliesModelModeAndEffortBeforeSend AgentDirectoryTest#macReportedChoicesControlVisibilityEffortAndConfiguration` |
| `agent-harness-switch-and-fork` | AC-02 | `AgentDirectoryDeviceTest#switchHarnessAndForkFromStartedChat AgentDirectoryTest#macReportedChoicesControlVisibilityEffortAndConfiguration` |
| `agent-start-reads-the-daemon` | AC-09 | `AgentStartTest#capabilityComesOnlyFromIdentifyAndDistinguishesOldDaemon AgentStartTest#paramsOmitEmptyHarnessAndUntrustedPaths AgentStartTest#replyMapsBoundTrustHomeOldOfflineWithoutRawBody` |
| `agent-tab-starts-from-first-message` | AC-09 | `AgentStartTest#composerPicksWinAndFirstMessageGetsStableTurnIdentity` |
| `new-chat-open-no-shift` | AC-09 | `AgentDirectoryDeviceTest#unstartedTabOpensWithoutVerticalShiftOnColdAndWarmFrames` |
| `agents-channel-comes-back` | RU-01 | `LiveRecoveryTest#agentChannelReopensWithoutReplacingTheMac` |
| `app-review-dead-controls` | LA-05 | `OnboardingDeviceTest#aTeamLoadFailureKeepsPersonalAndRetry` |
| `app-review-demo-walk` | LA-08 | `OnboardingDeviceTest#reviewAccountShowsItsReadyMacWithoutSetupInstructions` |
| `background-task-line` | AC-04 | `AgentToolDeviceTest#backgroundNoticeOpensAndClosesAnAcknowledgement` |
| `browser-keybar-fade` | BR-03 | `BrowserStreamControlsTest#fadeOnlyWhereKeysExtendBeyondTheStrip` |
| `browser-keybar-leaves-with-its-tab` | BR-03 | `BrowserStreamControlsTest#keyboardLeavesWithItsTab` |
| `browser-keyboard-height-only` | BR-03 | `BrowserStreamControlsTest#keyboardClipsTheOldFrameAtFullWidthUntilTheMacResizes` |
| `browser-localhost-server-down` | BR-01 | `BrowserDeviceTest#localhostDownOffersRetryAndMirror BrowserDeviceTest#localhostAccessRequiresConsentForTheShownPort` |
| `browser-mac-sign-in-consent` | BR-01 | `BrowserSiteDataTest#versionCapabilityAndPerMacConsentAreBothRequired BrowserDeviceTest#cancelMacSignInStaysInTheAndroidTab BrowserDeviceTest#disabledSharingNoticeCanBeDismissedWithoutLeavingAndroid` |
| `browser-mirror-file-url` | BR-01 | `BrowserFileTest#decodesOnlyTheMacPath` |
| `browser-pinch-zoom-safari-rule` | BR-02 | `BrowserPinchTest#zoomedPageKeepsTheWholePinchAndOnlyANewPinchOpensTheGrid BrowserDeviceTest#inwardPinchAtMinimumZoomOpensTheGrid` |
| `browser-site-data-destination` | BR-01 | `BrowserSiteDataTest#bindsReceiptToTheExactConsentedPageAndSite BrowserProfilesTest#profileIdentityIsStableAndOpaque` |
| `chat-model-switch-in-place` | AC-02 | Missing |
| `chat-audit-plain-words` | AC-08 | `AgentAuditTest#turnAndPausedQueueNeverEchoErrorBodies AgentAuditTest#failedEditRemovesAnEarlierOptimisticDiff` |
| `chat-content-pinned-to-composer` | GE-09 | `AgentComposerDeviceTest#newestMessageTracksDock ChiefComposerDeviceTest#chatContentPinnedToComposerKeepsLatestReplyVisible` |
| `chat-dock-drawn-height-no-commit` | AC-07 | `AgentComposerDeviceTest#dockDoesNotMutateDraftDuringRelayout` |
| `chat-first-page-short-newest-turn` | AC-07 | `AgentHistoryTest#olderPageCompletesPartialTurnWithoutDuplicatingLiveMessages` |
| `chat-indicator-whole-chat` | AC-07 | `AgentReadingTest#indicatorTraversesAllRowsAndTracksTheComposerViewport AgentReadingDeviceTest#thumbSeeksBothWaysWithoutOpeningAnotherWorkspaceTab` |
| `chat-jump-top-lands` | AC-07 | `AgentReadingDeviceTest#jumpStopsOnVisitedPageAndAnExplicitOlderReadAdvancesIt` |
| `chat-links-open` | AC-08 | `AgentRowsDeviceTest#linksUseWebHandlerRustNavigationAndArtifactReview AgentMarkdownTest#transcriptTextCannotAccessAndroidFilesOrLaunchArbitraryIntents` |
| `chat-long-turn-middle` | AC-07 | `AgentHistoryTest#longTurnReassemblesAcrossThreePagesWhileNewMessagesArrive AgentHistoryTest#pagingSkipsJoinedChunksAndRefusesAStuckCursor` |
| `chat-long-turn-older-page` | AC-07 | `AgentHistoryTest#longTurnReassemblesAcrossThreePagesWhileNewMessagesArrive AgentReadingDeviceTest#jumpStopsOnVisitedPageAndAnExplicitOlderReadAdvancesIt` |
| `chat-mac-look` | AC-03 | `AgentRowsDeviceTest#transcriptUsesPhoneGroundInBothAppearances` |
| `chat-polish-sender-copy-press` | AC-08 | `AgentRowsDeviceTest#senderOccursOnceAndCopyGlyphReturnsToRest AgentRowsDeviceTest#pressingToolDisclosureDoesNotWashTheRow` |
| `chat-read-on-phone-seen` | AC-09 | `AgentReadingTest#hiddenPausedScrolledAndDisconnectedFacesDoNotAcknowledge` |
| `chat-send-scrolled-up-no-abort` | AC-06 | `AgentComposerDeviceTest#sendFromHistoryReturnsToBottom` |
| `chat-slow-history-loading` | AC-09 | `AgentKeptTest#firstFrameShowsCachedRowsWhileAttachIsSlowAndNeverClaimsOfflineWithCache AgentHistoryTest#attachStatusAndAnOlderPendingRequestAreAppliedBeforeItsDecision` |
| `chief-bench-open-response-ends-with-the-commit` | RU-07 | `ChiefBenchDeviceTest#openResponseEndsAfterTheFrameContainingTheKeptTranscript` |
| `chief-caption-before-video` | CH-07 | `ChiefMediaDeviceTest#captionPrecedesAttachment` |
| `chief-composer-keyboard-relayout` | GE-09 | `ChiefComposerDeviceTest#chiefComposerKeyboardRelayoutKeepsControlsAndTranscript` |
| `chief-composer-second-line` | CH-02 | `ChiefComposerDeviceTest#chiefComposerSecondLineKeepsFieldAndSendAction` |
| `chief-conversation-window-bounded` | CH-02 | `ChiefWindowTest#historyRemainsBoundedWhileReaderAndPendingSendsStayPut` |
| `chief-drag-under-header-scrolls` | GE-04 | `ChiefGestureDeviceTest#dragJustBelowHeaderScrollsIntoEarlierMessages` |
| `chief-failure-log-asked-once-per-backend` | CH-04 | `ChiefTranscriptTest#failureProjectionIsPerMessageAndSurvivesUnrelatedStoreEvents` |
| `chief-field-glass-over-messages` | CH-02 | `ChiefComposerDeviceTest#chiefFieldGlassOverMessagesHasStableLayerOrder` |
| `chief-field-rim-steady` | CH-02 | `ChiefComposerDeviceTest#chiefFieldRimSteadyIsAccessibleAsOneField` |
| `chief-field-steady-height` | CH-03 | `ChiefComposerDeviceTest#chiefFieldSteadyHeightExposesComposerControls` |
| `chief-media-opens-as-messages` | CH-07 | `ChiefMediaDeviceTest#shortDragStaysAndLongDragDismisses ChiefMediaDeviceTest#videoPlaysAndReturnsToPoster` |
| `chief-media-returns-alone` | CH-07 | `ChiefMediaDeviceTest#closeRestoresOnlyOnePhoto ChiefMediaDeviceTest#videoPlaysAndReturnsToPoster` |
| `chief-message-box-side-tab-bar` | CH-02 | `ChiefComposerDeviceTest#chiefMessageBoxLeavesSideTabBarRoom` |
| `chief-message-cell-builds-what-it-shows` | CH-02 | `ChiefGestureDeviceTest#failedSendRendersOnlyItsOwnBadgeAndRetryRemovesIt` |
| `chief-message-shapes` | CH-07 | `ChiefMediaDeviceTest#decodedPhotoAcceptsSwipeReply ChiefMediaDeviceTest#replyWorksWithoutLoadedParent ChiefMediaDeviceTest#missingPhotoIsNeverABlankBalloon` |
| `chief-older-page-lands-near-top` | CH-02 | `ChiefWindowTest#pagingOlderKeepsTheReaderCloseToTheNewPage` |
| `chief-page-kept-pictures-no-wait` | CH-07 | `ChiefMediaReadTest#posterIsReadByOriginalHashAndVerifiedByItsOwnDigest` |
| `chief-scroll-indicator-reached-so-far` | CH-02 | `ChiefWindowTest#thumbShrinksOnlyAsTheReaderReachesEarlierPages` |
| `chief-scroll-indicator-whole-conversation` | CH-02 | `ChiefWindowTest#thumbKeepsWholeReachedHistoryAfterWindowEviction` |
| `chief-send-waits-for-link` | CH-04 | `ChiefOutboxDeviceTest#droppedLinkWaitsAndRestoresOriginalClientExactlyOnce` |
| `chief-status-bar-tap-stops-at-loaded-top` | CH-02 | `ChiefGestureDeviceTest#loadedTopStopsAtFirstRowAndLatestReturnsToEnd` |
| `chief-stays-on-its-mac` | CH-02 | `LiveSessionTest#onlyApprovedDevicesAreEligibleAndSelectionSurvivesOutages` |
| `chief-tab-main-conversation` | CH-01 | `ShellParityTest#tabOrderMatchesShellTabs ChiefHomeModelTest#rootMenuKeepsOtherChiefsSeparateFromNonChiefConversations ChiefRouteSmokeDeviceTest#moreMenuRoutesOtherChiefAndConversationBackToRoot ChiefRouteSmokeDeviceTest#mainRecipientSendsOnRootWithoutMirroringItsHistory` |
| `chief-teams-swipe` | GE-03 | `ChiefGestureDeviceTest#edgeOpensTeamsAndBubbleGestureReplies ShellDeviceTest#chiefTeamsSwipeKeepsTrackingWhenTheScrimAppears ShellParityTest#drawerUsesTheSameDistanceAndVelocityBoundariesAsIos` |
| `chief-videos` | CH-07 | `ChiefMediaRecordingsTest#decoderIsOnlyOfferedMovieBytes` |
| `closed-under-you` | WS-04 | `WorkspacePresentationTest#closedWorkspaceExitsAfterAnAuthoritativeListOnly` |
| `compile-app-and-tests` | RU-01 | `LinkTransportDeviceTest#rustContextInitializationAndCancellationAreIdempotent` |
| `compose-pill-own-frame` | WS-13 | `WorkspaceDialogsDeviceTest#newWorkspacePillOwnsOnlyItsFrame` |
| `compose-plus-dimmed-taps` | WS-13 | `WorkspaceDialogsDeviceTest#dimmedPlusOwnsTheTapAndNamesTheMac` |
| `composer-field-touch-light` | CH-03 | `ChiefComposerDeviceTest#composerFieldTouchLightFocusesTheInput` |
| `composer-grow-and-controls` | GE-09 | `AgentComposerDeviceTest#multilineFieldGrowsThenScrolls ChiefComposerDeviceTest#composerGrowAndControlsRemainVisibleAfterText` |
| `composer-menus-stable` | GE-09 | `AgentComposerDeviceTest#plusMenuRetainsFirstTap ChiefComposerDeviceTest#composerMenusStableExposeAttachmentAndSkillsActions` |
| `composer-notices-top-toast` | TE-04 | `TerminalNoticeDeviceTest#connectionNoticeAndRetryKeepTheDockInPlace TerminalNoticeDeviceTest#reconnectKeepsTheUnsentDraft` |
| `composer-picker-holds-still` | AC-02 | Missing |
| `composer-pickers-and-agents` | AC-02 | `AgentDirectoryDeviceTest#emptyTabAppliesModelModeAndEffortBeforeSend AgentDirectoryDeviceTest#switchHarnessAndForkFromStartedChat` |
| `composer-tall-glass-rim` | GE-09 | `AgentComposerDeviceTest#tallDraftKeepsSameBorderAndFill ChiefComposerDeviceTest#composerTallGlassRimSurvivesMultilineDraft` |
| `connection-section-order` | SE-06 | `SettingsDeviceTest#connectionSectionOrder` |
| `disk-read-off-main` | RU-07 | `TelemetryResourcesTest#diskReadRunsOffTheMainThreadAndReportsOnlyCapacity` |
| `drawer-over-host-bar` | WS-07 | `WorkspaceTabsDeviceTest#drawerStaysAboveHostControlsAcrossResume` |
| `feed-new-pill-lands-at-top` | FE-03 | `FeedTimelineUiTest#newPillKeepsReaderInPlaceAndJumpsToLatest` |
| `feed-reader-stays` | FE-01 | `FeedTimelineUiTest#arrivalsPreserveVisibleReader` |
| `feed-reply-above-keyboard` | FE-03 | `FeedTimelineUiTest#replyRevealsAboveKeyboardAndSendsThroughRustAction` |
| `feed-web-bodies-bounded` | FE-02 | `FeedTimelineUiTest#longMarkdownHasBoundedCollapsedHeight` |
| `file-preview-toolbar-one-group` | AR-02 | `FeedArtifactUiTest#htmlHasPreviewSourceAndOneMoreMenu` |
| `files-links-chips-below-bar` | TE-08 | `TerminalNoticeDeviceTest#filesAndLinksChipsClearTheBarAtBothSheetHeights` |
| `folder-browser-bar-labeled` | SE-08 | `WorkspaceFoldersDeviceTest#labeledActionsOpenTheSelectedFolder WorkspaceFoldersDeviceTest#terminalOnlyMacHasOneLabeledButton WorkspaceFoldersDeviceTest#hostRefusalDisablesBothStarts WorkspaceFoldersDeviceTest#loadingDisablesBothStartsUntilMacAnswers` |
| `glass-menu-close-shape` | CH-02 | `ChiefComposerDeviceTest#glassMenuCloseShapeCanOpenAndDismissMoreMenu` |
| `grid-bottom-bar` | WS-06 | `WorkspaceTabsOverviewDeviceTest#bottomBarKeepsTheCountCenteredAndMoreAtTheTop` |
| `ipad-tab-selection` | WS-07 | `WorkspaceTabsOverviewDeviceTest#selectionTracksTabIdsAndReusesCloseButtonFramesAfterResize` |
| `ipad-workspace-glass` | WS-05 | `WorkspacePresentationTest#toolbarContrastsWithThePageUnderIt` |
| `kit-macos-swift-test` | RU-04 | `TimeoutCopyTest#connectionFailuresDescribeRecovery` |
| `launch-session-restore` | LA-02 | `IdentityProtocolTest#launchChecksExpiryWithoutTreatingItAsAuthorization` |
| `link-notice-copy` | RU-01 | `LiveSessionTest#rawMacErrorsNeverReachTheUser` |
| `link-over-open-workspace` | LA-10 | `WorkspaceModelsTest#linksSelectOnlyTheAddressedWorkspaceOrTab` |
| `link-resume-keeps-link` | LA-11 | `LiveRecoveryTest#shortAppSwitchProbesAndKeepsTheAuthenticatedLink` |
| `list-refresh-keeps-rows` | GE-08 | `WorkspacePullRefreshTest#cachedRowsKeepTheirIdentityAndReaderWhileRefreshing` |
| `list-refresh-never-stuck` | GE-08 | `WorkspacePullRefreshTest#anUnansweredPullEndsAtTwoSecondsAndLateCompletionCannotRestartIt` |
| `list-refresh-rests-in-slot` | GE-08 | `WorkspacePullRefreshTest#wheelSettlesAboveTheFirstRowThenEasesOutAfterTheMinimumHold` |
| `list-refresh-wheel-only` | GE-08 | `WorkspacePullRefreshDeviceTest#heldPullShowsOneBareWheelThenRestoresTheFirstRow WorkspacePullRefreshDeviceTest#shortCancelledPullRestoresListWithoutArming` |
| `mac-folder-access` | SE-08 | `WorkspaceFoldersDeviceTest#firstUseShowsProtectedAndHiddenItems SettingsAccountTest#folderExceptionsAlwaysOverrideGlobalPermission WorkspaceFoldersDeviceTest#deniedAccessKeepsTypedPathWithoutBrowsing` |
| `mac-offline-reasons` | WS-01 | `WorkspaceMacStartTest#reasonFromPresenceSelectsSpecificOfflineCopyWithoutGuessingSleep IdentityPresenceWireTest#asleepOverridesAnOpenSocketAndLastSeenTakesPriority IdentityPresenceWireTest#standbyOnlyKeepsAnOfflineReasonWhenRelevant` |
| `mac-file-page-localhost` | BR-01 | `BrowserDeviceTest#localhostAccessRequiresConsentForTheShownPort BrowserFileTest#rejectsOtherHostsAndAmbiguousPaths` |
| `mac-file-page-whole` | BR-01 | `BrowserFileTest#handlesOldAndNewHeadersAndSplitUnicode BrowserFileTest#rejectsOtherHostsAndAmbiguousPaths BrowserFileTest#requiresExactlyThePromisedUtf8Bytes` |
| `mac-start-from-phone` | WS-04 | `WorkspaceMacStartTest#wakeOnlyForStandbyAndOnlyPresenceConfirmsSuccess WorkspaceMacStartWireTest#wakeMatchesThePairedIdentityProofAndIosVector` |
| `new-message-bar-on-keyboard` | CH-03 | `ChiefHomeDeviceTest#newMessageBarStaysAboveKeyboard` |
| `new-message-scroll-edge` | CH-03 | `ChiefHomeDeviceTest#newMessageScrollEdges` |
| `new-tab-refused-no-hang` | WS-11 | `WorkspaceTabResultTest#refusedNewTabKeepsTheRealSelectionWithoutRetrying WorkspaceTabResultTest#unansweredCreateReturnsWithoutPublishingTheTemporarySurface` |
| `new-tab-title-never-cut` | WS-07 | `WorkspaceTabsTest#newTabLabelAppearsOnlyAfterItsFullMeasuredWidthClearsTheEdge` |
| `new-workspace-failure-reason` | WS-04 | `WorkspaceDaemonTest#newWorkspaceFailureReason` |
| `new-workspace-toolbar-enables` | WS-13 | `WorkspaceDialogsDeviceTest#toolbarEnablesAfterRetryWithoutRecreatingTheActivity` |
| `onboarding-intro-strip` | LA-05 | `OnboardingDeviceTest#introPaginatesAndSkipStaysHiddenOnTheLastPage` |
| `pairing-launch-no-false-approve` | LA-07 | `IdentityProofTest#verifiesBothDirectionsAndWaitsForApproval` |
| `pairing-mac-identity` | LA-07 | `IdentityProofTest#neverSignsForAnotherMacOrAnUnverifiedChallenge` |
| `perf-dashboard-switch-on` | SE-09 | `SettingsDeveloperTest#everyDeveloperChoiceMatchesTheIosCatalog` |
| `perf-recording-shared` | SE-09 | `SettingsDeveloperTest#performanceRecordingRequiresMonitorAndExportsOnlyNumbers` |
| `photos-picker-slides-up` | AR-03 | `FeedMediaPickerUiTest#firstAndRepeatLaunchSlideUpForSingleAndMultipleSelection` |
| `quick-slide-dock-landing` | WS-07 | `WorkspaceTabsQuickSlideTest#dockedCardIsClampedAndScalesWithoutJump WorkspaceTabsQuickSlideTest#landingInterpolatesEveryEdgeAndTimingHasExactEnds WorkspaceTabsQuickSlideTest#firstMiddleAndLastLandMonotonicallyAcrossEveryFrame WorkspaceTabsQuickSlideTest#cancelledDragClearsThePreviewAndSelectionKeepsTheLiftedCard` |
| `read-first-kept-chat-first-frame` | AC-03 | `AgentKeptTest#firstFrameShowsCachedRowsWhileAttachIsSlowAndNeverClaimsOfflineWithCache` |
| `reconnect-after-drop` | RU-01 | `LiveRecoveryTest#daemonReattachesAfterTenAndSixtySecondOutages` |
| `reply-quote-line-gap` | CH-02 | `ChiefReplyThreadTest#replyCountIncludesNestedAnswersAndExcludesOtherThreads ChiefComposerDeviceTest#replyQuoteShowsTheAccessibleThreadCountAboveTheSwipeableReply` |
| `reply-to-reply-in-thread` | CH-02 | `ChiefReplyThreadTest#replyToAChildKeepsTheWireTargetAndShowsTheReply ChiefComposerDeviceTest#replyToAReplyAppearsInTheOpenThread` |
| `screen-share-portrait-refused` | SH-02 | `StreamOrientationDeviceTest#closingLandscapeViewerLeavesSystemOrientationUntouched` |
| `screen-share-vnc-rules` | SH-01 | `StreamDeviceTest#symbolsAndDeliveryComeFromRust` |
| `scroll-indicator-runs-to-composer` | GE-04 | `ChiefGestureDeviceTest#indicatorTrackEndsAtComposerAndClearsHeader AgentReadingDeviceTest#indicatorTrackEndsAtTheComposerBeforeAndAfterDraftGrowth` |
| `settings-scroll-steady` | SE-01 | `SettingsDeviceTest#settingsScrollSteady` |
| `shell-attaches-live-on-cold-launch` | LA-01 | `LiveColdLaunchDeviceTest#lateSessionReplacesOfflineWorkspaceAndSurvivesShellRebuild` |
| `sign-in-code-paste` | LA-04 | `OnboardingEmailTest#acceptsTypedAndPastedLettersAndDigits` |
| `sign-in-hands-off-to-setup` | LA-05 | `OnboardingRouteTest#returningAccountSkipsSetupAndOptionalQuestions` |
| `smoke-launch-sign-in` | LA-03 | `OnboardingDeviceTest#demoWelcomeDoesNotStartOAuth` |
| `still-pace-streaming-tab` | WS-06 | `WorkspaceTabsOverviewTest#streamingFramesAreReadOnlyOnceAtDeparture` |
| `stream-page-background` | BR-03 | `BrowserStreamControlsTest#pageBackgroundAcceptsOpaqueRgbOnly` |
| `swipe-between-tabs` | WS-09 | `WorkspaceTabsTest#pageReleaseUsesHalfWidthAndAReversedFlingCancels WorkspaceTabsTest#rubberBandAppliesOnlyPastEitherEnd WorkspaceTabsEdgeTest#contentPagingOwnershipMatchesIosRegions WorkspaceTabsEdgeTest#contentPagingScrollerAndAccessibilityRespectEdges` |
| `tab-bar-item-rests-after-press` | LA-08 | `ShellDeviceTest#pageOpeningDuringTabPressStaysOpenAndTheTabReturnsAtRest` |
| `tab-chip-menu` | WS-07 | `WorkspaceTabsDeviceTest#chipTapOpensTheActivePageMenuWithQuickSlideOnAndOff` |
| `tab-drawer-menu` | WS-07 | `WorkspaceTabsTest#drawerKeepsOrderAndPaletteRetainsTheLongListForEachPage WorkspaceTabsDeviceTest#drawerCanPinAndRenameThenPaletteFindsHiddenActions` |
| `tab-grid-edges-zoom` | WS-06 | `WorkspaceTabsOverviewTest#swipeReleaseMatchesTabsKitProjectionAndVelocity` |
| `tab-overview-every-tab` | WS-06 | `WorkspaceTabsOverviewTest#pinnedRowsPrecedeRegularRowsWithoutChangingTheirRelativeOrder WorkspaceTabsOverviewTest#cardShowsTheGroupThenTheMacScreenAndNeverAUsageEstimate WorkspaceTabsOverviewTest#customColorAndPictureIconsMatchTheMacCardFallbacks WorkspaceTabsOverviewDeviceTest#groupCardsStackAboveTheScreenAndLeaveTheCloseTargetFree` |
| `tab-plus-always` | WS-07 | `WorkspaceTabsNewTabTest#plusStaysAvailableOfflineButExplainsWhyActionCannotProceed WorkspaceTabsNewTabTest#reconnectingAndFailedStatesAreBounded WorkspaceTabsTest#stripCanReachNewTabButContentCannot` |
| `tab-preview-stills` | WS-06 | `WorkspaceTabsOverviewDeviceTest#movingViewsBecomeStillPicturesWhenTheGridOpens` |
| `tab-zoom-out-keyboard` | WS-06 | `WorkspaceTabsOverviewDeviceTest#shortPinchKeepsEditorFocusAndCommittedPinchReleasesIt WorkspaceTabsOverviewTest#pinchDefersToZoomedContentAndCanReverseBeforeRelease` |
| `tagged-simulator-isolation` | RU-10 | `CaptureIsolationTest#onlyExplicitEmulatorsCanBeConfiguredAndFailureRestoresTheirSettings` |
| `team-drawer-swipe-asks-each-class-once` | GE-03 | `ChiefGestureDeviceTest#drawerOpensOnEmptyTranscriptButEditorKeepsText` |
| `terminal-attach-names-its-place` | TE-01 | `TerminalProtocolTest#attachUsesTheDaemonGenerationAndDurableIdentity` |
| `terminal-burst-as-the-end-is-left` | TE-02 | Missing |
| `terminal-composer-always` | TE-04 | `TerminalChatDockDeviceTest#everyConnectionStateKeepsItsOwnKeyRowAndComposer` |
| `terminal-composer-bar` | TE-04 | `TerminalNoticeDeviceTest#pasteGlyphMatchesTheShiftAndTabKeysInLightAndDark` |
| `terminal-composer-empty-return` | TE-03 | `TerminalComposerDeviceTest#emptySendMeansReturnOnlyInAFullScreenProgram` |
| `terminal-dock-every-tab` | TE-09 | `TerminalChatDockDeviceTest#everyConnectionStateKeepsItsOwnKeyRowAndComposer TerminalChatUiTest#chatHidesTheTerminalDockAndFindDismissesWithoutChangingFaces` |
| `terminal-dropped-rows-one-frame` | TE-02 | Missing |
| `terminal-field-dark-themes` | TE-04 | `TerminalComposerDeviceTest#coloredDarkThemesKeepTheirTintAtOneThreeNineAndSixteenLines` |
| `terminal-field-steady-height` | TE-04 | `TerminalComposerDeviceTest#rimAndFillStaySteadyAsTheFieldGrows` |
| `terminal-first-attach` | TE-01 | `TerminalDeviceTest#firstFrameAndComposerReachTheSameShell` |
| `terminal-first-open-rows` | TE-07 | `TerminalSizeDeviceTest#firstOpenRowsFillBothTerminalTabsAndBack` |
| `terminal-key-armed-no-spill` | TE-05 | `TerminalKeysDeviceTest#armedTintStaysInsideCap` |
| `terminal-key-row-edges` | TE-05 | `TerminalKeysDeviceTest#pinnedKeysSurviveScroll` |
| `hardware-command-delete` | TE-03 | `TerminalControlsTest#commandArrowsEditTheLineWithoutInjectingLiteralGlyphs` |
| `terminal-key-row-layout` | TE-05 | `TerminalKeysDeviceTest#keyRowStaysBetweenGridAndComposer` |
| `terminal-keybar-customize` | TE-05 | `TerminalKeysDeviceTest#customKeysCanBeAddedAndRemoved SettingsCatalogTest#keyBarRecoversFromMissingOrStalePreferencesAndPreservesOrder` |
| `terminal-keyboard-fullscreen-app` | TE-07 | `TerminalSizeDeviceTest#keyboardFitsTheFullscreenAppAndPreservesTheShellGrid` |
| `terminal-keyboard-toggle-composer` | TE-04 | `TerminalKeysDeviceTest#keyboardTogglePreservesField` |
| `terminal-knob-light-theme` | TE-06 | Missing |
| `terminal-loading-cover-above-composer` | TE-01 | `TerminalDeviceTest#loadingCoverEndsAboveComposer` |
| `terminal-new-tab-attaches` | TE-01 | `TerminalProtocolTest#newTabBecomesAttachableOnlyWhenListed` |
| `terminal-oldest-rows-stay` | TE-02 | Missing |
| `terminal-older-rows-one-frame` | TE-02 | Missing |
| `terminal-open-no-false-shell-ended` | TE-01 | `TerminalProtocolTest#aParkedShellCanStartWhenShown` |
| `terminal-parses-at-its-size` | TE-02 | `TerminalDeviceTest#rendererParsesReplayAtItsDeclaredGrid` |
| `terminal-prompt-while-older-rows-load` | TE-02 | Missing |
| `terminal-scroll-while-streaming` | TE-02 | `TerminalDeviceTest#scrollingWhileStreamingKeepsPaintedRowsAndCanReturnToTheTail` |
| `terminal-size-claim-release` | TE-07 | `TerminalProtocolTest#backgroundAndLockReleaseTheClaimAndResumeReclaims` |
| `terminal-size-steady-under-output` | TE-07 | `TerminalSizeDeviceTest#gridIsSteadyWhileOutputAdvances` |
| `terminal-size-yields-every-leave` | TE-07 | `TerminalProtocolTest#onlyTheVisibleFocusedTerminalFaceCanClaim` |
| `terminal-status-bar-tap` | TE-02 | Missing |
| `terminal-third-party-keyboard` | TE-03 | `TerminalKeysDeviceTest#joystickAndTypingUseGhostty TerminalControlsTest#committedTextArrivesExactlyOnceEvenWhenImeFinishesImmediatelyAfterCommit` |
| `terminal-top-bounce` | TE-02 | Missing |
| `terminal-tui-keyboard-resize` | TE-07 | `TerminalSizeDeviceTest#tuiResizesOncePerKeyboardToggle` |
| `terminal-tui-line-scroll-and-input` | TE-06 | `TerminalKeysDeviceTest#joystickAndTypingUseGhostty` |
| `terminals-after-mac-reregisters` | TE-01 | `TerminalProtocolTest#aReregisteredMacCannotUseAnOfflineMacsSlot` |
| `top-bar-scroll-edge` | GE-04 | `ChiefGestureDeviceTest#transcriptScrollsBehindTheFixedHeaderInBothDirections` |
| `top-scroll-edge` | GE-04 | `ChiefGestureDeviceTest#transcriptScrollsBehindTheFixedHeaderInBothDirections` |
| `updating-top-toast` | WS-01 | `WorkspacePresentationTest#updatingWaitsTenSecondsAndYieldsToConnectionOrPull` |
| `video-streaming` | CH-07 | `ChiefMediaReadTest#linkLossResumesFromVerifiedLength ChiefMediaReadTest#posterIsReadByOriginalHashAndVerifiedByItsOwnDigest ChiefMediaDeviceTest#videoPlaysAndReturnsToPoster` |
| `whole-list-in-pages` | RU-06 | `LiveSessionTest#pagingUsesHostCursorAndCatchesUpBeforePublishing` |
| `window-home-not-a-workspace` | WS-01 | `WorkspaceDaemonTest#windowHomeNotAWorkspace` |
| `workspace-edge-back-swipe` | WS-10 | `WorkspaceTabsTest#pageRespectsTerminalControlsAndRemoteContent WorkspaceTabsEdgeTest#edgeBackOwnsOnlyLeadingStripAndOutwardMotion WorkspaceTabsEdgeTest#edgeBackRejectsUnavailableAndVerticalOrInwardDrags` |
| `workspace-group-fold` | WS-14 | `WorkspacePlanDeviceTest#nativeGroupsCanBeFoldedAndUnfoldedWithoutDroppingLaterLooseRows WorkspacePresentationTest#sameGroupReflectsMacFoldUntilThePhoneOverridesIt` |
| `workspace-groups-follow-document` | WS-14 | `WorkspacePlanDeviceTest#sidebarDocumentWinsOverPersonalPlacesAndGroupMetadata` |
| `workspace-groups-on-first-list` | WS-14 | `WorkspacePlanDeviceTest#firstFrameOnReconnectKeepsOnlyTheSameMacsArrangement` |
| `workspace-row-selection-clears` | WS-03 | `WorkspaceListDeviceTest#tappingThenReturningLeavesNoRowSelected WorkspacePresentationTest#selectionOnlyMarksVisibleDetailOnTheSameMac` |
| `workspaces-bind-on-slow-link` | WS-01 | `LiveSessionTest#noCrossGenerationPageMergeOrLoopOnStalledPage` |
| `workspaces-channel-lost` | WS-01 | `LiveSessionTest#staleCursorOrMissingRowRecoversFromOneWholeRead` |
| `workspaces-empty-group-fold` | WS-14 | `WorkspacePlanDeviceTest#emptyGroupFoldsSurviveRefreshRelaunchAndFirstMember` |
| `workspaces-empty-mac-loads` | WS-01 | `WorkspacePresentationTest#cachedEmptyMacStaysEmptyDuringReconnect` |
| `workspaces-empty-state` | WS-01 | `WorkspacePresentationTest#emptyStatesDistinguishMissingMacOfflineEmptySearchAndFailure` |
| `workspaces-first-load-no-blank-frame` | WS-01 | `WorkspacePresentationTest#initialRowsReplaceSkeletonWithoutIntermediateEmptyPage` |
| `workspaces-large-type` | GE-10 | `WorkspaceListLargeTypeDeviceTest#connectionBannerReservesSpaceAtEveryTextSize WorkspaceListLargeTypeDeviceTest#largeNamesPreserveWholeWordsWhenScrolling WorkspaceListLargeTypeDeviceTest#blankDetailTakesNoExtraLine` |
| `workspaces-live-structure` | WS-03 | `LiveSessionTest#pagingUsesHostCursorAndCatchesUpBeforePublishing` |
| `workspaces-mac-order` | WS-03 | `WorkspacePlanDeviceTest#sidebarDocumentWinsOverPersonalPlacesAndGroupMetadata` |
| `workspaces-mac-starting` | WS-01 | `WorkspaceMacStartTest#scopedStartupSupersedesLoadingAfterQuietInterval LiveEventsTest#onlyMacStartupProgressExtendsSetupAndReadyRestoresTheUsualDeadline` |
| `workspaces-minute-tick-only-while-shown` | WS-03 | `WorkspacePresentationTest#listClockSleepsWhileAwayAndCatchesUpOnReturn` |
| `workspaces-navbar-after-route` | WS-05 | `WorkspaceListDeviceTest#directTerminalRouteReturnsToListWithAllActions WorkspacePresentationTest#backFromRoutedWorkspaceRestoresNavigationAndList` |
| `workspaces-offline-once` | WS-01 | `WorkspaceMacStartTest#allOfflineOwnsOneNoticeAboveKeptRowsOrOnTheEmptyPage` |
| `workspaces-pull-reads-macs-at-once` | GE-08 | `WorkspaceListRefreshMacTest#workspacesPullReadsMacsAtOnce WorkspaceListRefreshMacTest#lateMacStillPublishesAfterPullTimesOut WorkspaceListRefreshMacTest#pullsJoinTheActiveListAndTwentyEditsShareJustOneMore` |
| `workspaces-reader-under-load` | WS-03 | `WorkspacePresentationTest#readingAnchorSurvivesNewRowsStatusChangesAndFoldedSections` |
| `workspaces-search-open-no-jump` | WS-03 | `WorkspaceListDeviceTest#searchOpensMatchedWorkspaceAndBackRestoresFilteredRows ShellDeviceTest#searchIsAnActionAndSettingsKeepsItsOwnStack` |
| `appearance-app-icon-inline` | SE-03 | `AppearanceAndNoticeDeviceTest#inlinePickerChangesTheLauncherAndSurvivesRelaunch SettingsCatalogTest#appIconSearchLandsOnAppearanceWithNoExtraPage` |
| `browser-open-default-every-tab` | BR-01 | `AndroidBrowserOpenDefaultParityTest#untouchedTabsFollowTheLivePreference AndroidBrowserOpenDefaultParityTest#aTabWithItsOwnChoiceDoesNotMoveWhenTheDefaultChanges` |
| `chat-top-load-earlier` | AC-07 | `AgentReadingDeviceTest#jumpStopsOnVisitedPageAndAnExplicitOlderReadAdvancesIt` |
| `chief-failed-reply-try-again-inline` | CH-05 | `ChiefGestureDeviceTest#failedReplyRetriesInlineAndKeepsTheComposerDraft ChiefGestureDeviceTest#failedReplyRetryRequiresConsentWithoutLosingDraft` |
| `chief-photo-picker-confirm` | CH-07 | `ChiefParityFlowsTest#chiefPhotoPickerConfirmClosesDrawerAndKeepsBothPickedPhotos ChiefMultiPhotoDeviceTest#chiefPhotoPickerConfirmKeepsBothPickedPhotosAndRemoveOneWorks` |
| `chief-return-keeps-place` | CH-02 | `ChiefWindowTest#chiefReturnKeepsTheReaderAnchorThroughAReconnectedSnapshot ChiefComposerDeviceTest#chiefReturnKeepsDraftAndComposerKeyboardReadyAfterLifecycleReturn` |
| `chief-tab-unread-badge` | CH-01 | `ChiefParityFlowsTest#chiefUnreadBadgeClearsOnOpenAndRelaunchReadCursorThenCountsNewReply` |
| `chief-top-taps-read-one-page` | CH-02 | `ChiefMultiPhotoDeviceTest#chiefTopTapsReadOnlyOneLoadedPageAndKeepComposerResponsive ChiefParityFlowsTest#chiefTopTapsCoalesceWhileLandingAndReopenAfterThePageFinishes` |
| `compose-open-recent-one-list` | CH-03 | `WorkspaceDialogsDeviceTest#openRecentExpandsInPlaceAndCollapsesWithoutMovingThePrimary` |
| `compose-rows-move-as-one` | CH-03 | `WorkspaceDialogsDeviceTest#composeRowsKeepIconAndTitleTogether` |
| `composer-back-swipe` | GE-09 | `ComposerBackSwipeDeviceTest#terminalPredictiveBackCancelKeepsDraftImeAndRigidComposer ComposerBackSwipeDeviceTest#standaloneAgentPredictiveBackCancelKeepsComposerAttached ComposerBackSwipeDeviceTest#pushedChiefPredictiveBackCancelKeepsDraftAndComposerAttached ComposerBackSwipeDeviceTest#terminalPredictiveBackCommitPopsTheRealWorkspacePage` |
| `composer-device-picker` | WS-13 | Missing |
| `composer-no-scroll-indicator` | GE-09 | `ChiefComposerDeviceTest#chiefComposerLongDraftHasNoScrollIndicatorSemantics TerminalComposerDeviceTest#terminalComposerLongDraftHasNoScrollIndicatorSemantics` |
| `composer-pull-follows-finger` | GE-09 | `ChiefComposerDeviceTest#chiefComposerPullGestureKeepsBarWithinVisibleWindow ComposerBehaviorTest#composerPullFollowsMostlyDownwardFingerWhileKeyboardIsVisible` |
| `feed-math-standin` | FE-02 | `FeedTimelineUiTest#feedEquationsReachASynchronizedWebViewPaint` |
| `grid-more-every-workspace-action` | WS-06 | `WorkspaceListDeviceTest#overviewMoreSharesWorkspaceGroupPinAndReadActions` |
| `grid-more-no-new` | WS-06 | `AndroidGridMoreNoNewParityDeviceTest#gridMoreOmitsNewWhileTheBottomBarOffersNew` |
| `grid-workspace-menu` | WS-06 | `WorkspaceListDeviceTest#overviewMoreSharesWorkspaceGroupPinAndReadActions` |
| `ios-18-toolbar-build` | RU-04 | `WorkspaceTabsOverviewDeviceTest#bottomBarKeepsTheCountCenteredAndMoreAtTheTop` |
| `menus-hold-still` | GE-04 | `AndroidMenusHoldStillParityTest#capturedRowsRemainStableWhenTheLiveSourceChanges` |
| `menus-hold-still-rows` | GE-04 | `AndroidMenusHoldStillRowsTest#pageHistoryUsesFreshCursorAndRejectsReplacedEntries MenusHoldStillRowsDeviceTest#chatMoreKeepsPinInPlaceAndTapsTheLatestHandler MenusHoldStillRowsDeviceTest#directoryHoldKeepsArchiveWhileTheRowUpdates MenusHoldStillRowsDeviceTest#artifactHoldSurvivesMetadataUpdates MenusHoldStillRowsDeviceTest#previewMoreKeepsTheOriginalOptionsWhileTextLoads MenusHoldStillRowsDeviceTest#tabHistoryHoldsLabelsAndResolvesCurrentSelection MenusHoldStillRowsDeviceTest#pageBackTapsOnceAndHoldsOnlyEarlierPages MenusHoldStillRowsDeviceTest#pageForwardTapsOnceAndHoldsOnlyLaterPages MenusHoldStillRowsDeviceTest#inspectorMoreHoldsThroughArrivalsAndCopiesLatestMatchesInOrder MenusHoldStillRowsDeviceTest#inspectorOpensFromSessionInfoShowsDetailAndDisablesCopyForNoMatches` |
| `new-agent-chat-only` | AC-02 | `AndroidNewAgentChatOnlyParityDeviceTest#newTabListsOnlyNewAgentChat` |
| `photo-library-one-tap` | AR-03 | `ChiefHomeDeviceTest#photoLibraryOneTapClosesChiefMenuAndStartsPicker FeedMediaPickerUiTest#firstAndRepeatLaunchSlideUpForSingleAndMultipleSelection AgentComposerDeviceTest#plusMenuRetainsFirstTap` |
| `tab-grid-card-opens-at-once` | WS-06 | `AndroidTabGridCardParityDeviceTest#tappingAnotherCardLeavesTheGridForItsLivePage` |
| `tab-select-bar` | WS-06 | `WorkspaceTabsOverviewDeviceTest#selectionTracksTabIdsAndReusesCloseButtonFramesAfterResize` |
| `terminal-detach-reattach` | TE-01 | `TerminalProtocolTest#detachClassifiesTheReasonWithoutWritingIntoTheMirror TerminalProtocolTest#detachedKeystrokesLeaveOnceAndOnlyForTheSameTerminal TerminalNoticeDeviceTest#takeoverWaitsForRetryOrTypingAndKeepsTheDraft` |
| `terminal-dock-page-swipe` | TE-09 | `WorkspaceTabsTest#pageRespectsTerminalControlsAndRemoteContent WorkspaceTabsDeviceTest#terminalComposerAndBottomEdgePageButKeysAndEditingStayOnTheTerminal` |
| `terminal-open-home-path` | TE-08 | `TerminalLinksDeviceTest#longPressSelectsTheWholePrintedHomePathAndOpensTheMacTab` |
| `terminal-rows-on-screen-while-streaming` | TE-11 | `TerminalDeviceTest#scrollingWhileStreamingKeepsPaintedRowsAndCanReturnToTheTail` |
| `terminal-tap-osc8-link` | TE-08 | `TerminalLinksDeviceTest#linkMetadataMatchesIosFinderVectorsAcrossWrapsAndSelection TerminalLinksDeviceTest#selectingAnOsc8LabelOffersItsDestinationWithoutOpeningIt TerminalLinksDeviceTest#tappingAPublicAddressOpensOnceWithoutASelectionMenu` |
| `toast-action-centered-two-lines` | GE-04 | `AppearanceAndNoticeDeviceTest#retryCentersOnWholeFailureMessageInBothThemes` |
| `top-bar-glass-match` | GE-04 | `WorkspacePresentationTest#toolbarContrastsWithThePageUnderIt` |
| `workspace-title-sidebar-label` | WS-03 | `AndroidWorkspaceTitleParityTest#explicitAndMacLabelsWinBeforeTheFrontTabFallback AndroidWorkspaceTitleParityTest#homeDockIsExcludedFromTheWorkspaceList` |
| `workspaces-archive-pin-in-group` | WS-03 | `WorkspaceArrangementParityTest#onlyRootPinsMoveInTheBandAndGroupPinsHonorInheritedArchive WorkspacePlanDeviceTest#pinnedBandContainsOnlyRootTilesAndTheMacStartsWithItsPinnedGroup` |
| `workspaces-pinned-matches-mac` | WS-03 | `WorkspaceArrangementParityTest#bandOnlyMacDoesNotFallBackToItsOldPersonalGroup WorkspaceArrangementParityTest#onlyRootPinsMoveInTheBandAndGroupPinsHonorInheritedArchive WorkspacePlanDeviceTest#pinnedBandContainsOnlyRootTilesAndTheMacStartsWithItsPinnedGroup` |
| `workspaces-read-mark-follows-row` | WS-03 | `WorkspaceArrangementParityTest#openingOnThisDeviceAndExplicitMarksShareTheRowState WorkspaceListDeviceTest#swipeAndLongPressFollowThisPhonesOpenAndExplicitMarks` |
| `workspaces-row-move-to-group` | WS-03 | `WorkspaceListDeviceTest#rowCanMoveToAnExistingGroupThenRemoveWithoutASubmenu` |
