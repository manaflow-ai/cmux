public import CmuxNextAccount
import CmuxNextDictation
public import CmuxNextDesign
public import CmuxNextSettings
public import Foundation

/// A request the page posts to `window.webkit.messageHandlers.agentSession`:
/// `{id, method, params}`. Only host-owned methods reach Swift; chat actions
/// run in the page against the agent engine.
public nonisolated enum AgentPaneRequest: Equatable, Sendable {
    /// The page loaded and wants the handshake.
    case ready
    /// This Mac's opt-in iMessage connector. No daemon, peer or send operation.
    case imessage(AgentPaneIMessageAction)
    /// The page lost its daemon and wants a fresh handshake (a restarted
    /// daemon has a new port and token), without starting one.
    case reconnect
    /// A bounded element report from the debug app-owned webview picker.
    case uiPointerReport(String)
    /// The page switched to or created `sessionId`; the host keeps it so a
    /// reload or relaunch of the pane shows the same session.
    case persistSession(String)
    /// `chat.missing` with `{session, reason}`: the page says this tab's chat isn't available
    /// (`notListedAtOpen`, `leftListWhileShown`); the host logs it, so the views can be counted.
    case missingChat(session: String, reason: String)
    /// A new chat's typed text before it has a session (`chat.unsentDraft`, cx-z5vd): the App
    /// keeps it with the tab, so a relaunch opens the chat with it.
    case unsentDraft(String)
    /// What a new chat leaves when its tab opens another chat (`chat.leftover`, cmux#32276): its
    /// typed text and prompts held for a trust answer, kept for its window's next new chat.
    case newChatLeftover(String)
    /// A New Tab page showed that leftover as its draft (`chat.leftoverTaken`): its window's slot gives it up.
    case newChatLeftoverTaken(String)
    /// A settled transcript scroll's frame intervals in milliseconds, at
    /// most ``maximumPacingFrames``; returns the native display interval and rate mode.
    case framePacing([Double])
    /// Applies the page's adaptive rate decision; fixed-rate panes ignore it.
    case renderRate(Bool)
    /// The new tab page chose a terminal or browser: replace the tab with
    /// one, running or opening `text` (a command, a URL or a search), a
    /// terminal in `cwd` when the page picked a folder.
    case openTab(AgentPaneOpenTab)
    /// The command typed after `!` so far, whole each time, while the
    /// terminal that replaces the page is being made (`tab.typeAhead`).
    case typeAhead(String)
    /// Opens a redeemed durable Run attempt's terminal on its enrolled worker (`run.attach`).
    case runAttach(AgentPaneRunAttach)
    /// `run.attach` whose params break its contract or whose endpoint expired; nothing opens.
    case invalidRunAttach
    /// Shell mode (`!` first in the composer or the new tab field): run
    /// `command` in `cwd` (``AgentPaneShell``); answers `{id}`. Only with a
    /// real gesture in the pane.
    case shellRun(command: String, cwd: String?)
    /// `shell.read {id, after}`: the run's output from byte `after`.
    case shellRead(id: String, after: Int)
    /// `shell.stop {id}`: interrupt the run's process group.
    case shellStop(id: String)
    /// `shell.complete {line, cwd}`: Tab in shell mode. `line` is the text before the caret; the
    /// user's own shell lists the candidates (``AgentPaneShellCompletion``). Only with a real
    /// gesture in the pane: completion functions run code.
    case shellComplete(line: String, cwd: String?)
    /// The agent picked on the new tab screen, to remember for the next
    /// new tab (`newTab.remember`).
    case rememberNewTab(AgentPaneRememberedPick)
    /// The new tab page's style switch (`newTab.setTemplate`): ``AgentPaneNewTabEdit``.
    case editNewTab(AgentPaneNewTabEdit)
    /// The New Tab page player's control (`nowPlaying.command {command, seconds}`).
    case nowPlaying(AgentPaneNowPlaying.Command)
    /// `readAloud.speak` / `readAloud.stop`: the speaker under a message (``AgentPaneReadAloud``).
    case readAloud(AgentPaneReadAloud.Command)
    /// The new tab page got its first user input (`newTab.touched`); a
    /// touched page is never recycled into the prewarm pool.
    case touched
    /// The page's New Tab context at once (`newTab.context`), before the
    /// handshake that waits for acpmux: a cold New Tab page draws its frame
    /// (layout, field, empty list) at first render (cx-0rpl.10).
    case newTabContext
    /// The identified New Tab field mounted and took DOM focus.
    case newTabInputReady(String)
    /// A local page's newest chats as JSON text (`newTab.warm {warm}`): the next New Tab page's
    /// context carries it (``AgentPaneNewTab/warm``), so its first frame lists them.
    case newTabWarm(String)
    /// The location bar picked an open tab or workspace: go there.
    case jump(AgentPaneJumpTarget, id: String)
    /// The new tab page asked to change a kind's New shortcut.
    case editShortcut(AgentPaneTabKind)
    /// The new tab page asked the app to run a user facing action. `session`, when the page names
    /// one (the title menu's Bring Back Local), binds it to that chat: the app runs it only while the
    /// tab still shows it. `environment`: New Cloud Machine's Cloud environment (`env_…`), from the
    /// composer's Environment chip; its setup dialog starts on that environment. `handoff`: New Cloud
    /// Chat's one-time token from the page (`/side --on cloud`), handed to the tab it opens. `app`: the editor id
    /// a folder action (``AgentPaneModel/folderActions``) opens in, from the page's Open In ▸. `repo` and
    /// `returnTo`: Connect GitHub's (`accounts.githubConnect`) from a chat's card, the failed call's
    /// `OWNER/REPO` and the chat's own link, each dropped when malformed.
    case runAction(String, session: String? = nil, environment: String? = nil, handoff: String? = nil, app: String? = nil,
                   repo: String? = nil, returnTo: String? = nil, org: String? = nil, mode: String? = nil,
                   queued: Int? = nil, hasDraft: Bool? = nil, sessions: [String]? = nil, priority: String? = nil)
    /// `editors.list`: the code editors installed on this Mac, the default first (the page's Open In ▸ submenus).
    case editorsList
    /// The new-tab project picker asked for the explicit Browse… fallback.
    case browseProject
    /// "Choose Folder…" (`workspace.chooseFolder`): the native folder sheet that sets the
    /// workspace's agent folder, after a real gesture (AGENT-CWD-FOR-FOLDERLESS-WORKSPACE).
    case chooseFolder
    /// A folder the user picked for a chat (`workspace.useFolder {cwd, confirm}`, cx-nn3e): the
    /// host answers whether it is used at once, asked about first (the home folder) or refused
    /// (`/`, above the home folder). `confirm` is the user's answer to the question, on its click.
    case useFolder(String, confirm: Bool)
    /// Choose Folder… for a chat whose folder is missing (`chat.folder.choose`, cx-nn3e.1).
    case chooseChatFolder
    /// The Share dialog's op on this pane's own chat (`share.op {op, ...}`, ``AgentPaneShareOp``).
    /// `session`, when the page names one, is the chat the dialog opened on: refused once the tab shows another.
    case shareOp(AgentPaneShareOp, session: String? = nil)
    /// The summary panel's Attach files or folders (`chat.attach.choose`): the native open panel,
    /// after a real gesture, for a chat on this Mac.
    case chooseAttachments
    /// `chat.attach.dropped {kind, names, gestureAt}`: where on this Mac the files of the person's
    /// native drop or paste taken at `gestureAt` are, for a chat on this Mac (``AgentPaneDroppedPaths``).
    /// The names are the person's files: never logged.
    case attachDropped(AgentPaneDroppedPaths.Kind, names: [String], gestureAt: TimeInterval? = nil)
    /// `chat.attach.source {kind, names}`: which app each file of the person's drop or paste came
    /// from (``AttachmentSource``), for its chip's corner icon. The names are never logged.
    case attachSource(AgentPaneDroppedPaths.Kind, names: [String], gestureAt: TimeInterval? = nil)
    /// `chat.attach.external`: the files another app sent to this chat, which the page adds as a
    /// drop's (``AgentPaneDroppedPaths/hold(external:claimed:)``).
    case attachExternal
    /// `attachment.sourceIcon {bundleId}`: an attachment source's app icon, as a small data URL.
    case attachmentSourceIcon(String)
    /// Returns bounded recent project paths for the new-tab picker.
    case listProjects(String?)
    /// `project.icon {cwd}`: the project's own favicon for its picker badge, as a small data URL.
    case projectIcon(String)
    /// `folder.complete {path}`: an absolute folder's subfolders, for the New Tab omnibar's
    /// "Start an agent in a folder" rows (``AgentPaneFolderCompletion``).
    case completeFolder(String)
    /// `agent.avatar {sessionId}`: the person's own avatar for agent session `sessionId`, as a small
    /// data URL, for its cards and sender chip; none answers nothing.
    case agentAvatar(String)
    /// `agent.avatar.set {sessionId}`: the menu's Set Avatar…: the native open panel, then the upload.
    case setAgentAvatar(String)
    /// `agent.avatar.remove {sessionId}`: Remove Avatar: the session's harness mark again.
    case removeAgentAvatar(String)
    /// `agent.mini {}`: the agent session the floating mini (the Chief pet) stands for, as
    /// `sessionId`; null while it is the Chief's. The chat menu's Show in Mini row reads it.
    case miniSubject
    /// `agent.mini.show {sessionId}`: Show in Mini for agent session `sessionId`; null gives the
    /// mini back to the Chief.
    case showInMini(String?)
    /// `chief.face {chief}`: the name and avatar Chief `chief` (a participant id, `agent_mux` or
    /// `agent_…`) shows in the sidebar and Home, for a message it sent this chat (acpmux
    /// `fromChief`, manaflow-ai/cmux#27914): `name`, and `src` (a small data URL) or `text`.
    case chiefFace(String)
    /// `harness.symbol {name}`: a custom harness's SF Symbol icon as a template PNG `data:` URL
    /// (``HarnessSymbolImages``); a name this Mac cannot draw answers nothing.
    case harnessSymbol(String)
    /// `chats.open {key}`: a device chat card (`harness:sessionId`) the New Tab page shows,
    /// opened through the app's shared Open Chat path.
    case openChat(String)
    /// `chats.resume {ref}`: `/resume <ref>` in the composer: the chat a pasted session id, id start,
    /// transcript path or resume command names, resumed through the app's shared Open Chat path.
    case resumeChat(String)
    /// `chats.openInTerminal {key}`: Open in Terminal from an All chats row's right-click menu.
    case openChatInTerminal(String)
    /// `chats.watch {key}`: View Only from an All chats row's right-click menu.
    case watchChat(String)
    /// `environment.list|save|remove`: the New Tab page's saved environments (``AgentPaneEnvironmentRequest``).
    case environment(AgentPaneEnvironmentRequest)
    /// The new chat folder picker's GitHub section (``AgentPaneGitHubRequest``, ``AgentPaneModel/gitHub``).
    case gitHub(AgentPaneGitHubRequest)
    /// The new-tab omnibar invoked a host-owned action id.
    case appAction(String)
    /// The chat header's tools and "..." menu: run app action `id` (one of
    /// ``AgentPaneModel/headerActions``) on this chat's tab, a split in `cwd`
    /// when given. `toggle` (a quick action's `mode: "toggle"`, acpmux
    /// header/quickActions.ts) closes the split this tab's button opened
    /// when it is still there, else opens one.
    case paneAction(String, cwd: String? = nil, toggle: Bool = false)
    /// The header's Changes or an edited-files card naming a chat turn (`pane.action {id:
    /// "openDiffViewer", cwd, mode, turn}`): the diff beside the chat, with that turn as its Last
    /// turn (``AgentPaneDiffTurn``).
    case diffTurn(AgentPaneDiffTurn, cwd: String?, toggle: Bool)
    /// The header's Changes or an edited-files card carrying the turn's own patch (`pane.action {id:
    /// "openDiffViewer", cwd, mode, patch}`): a folder in no repository, or a turn that wrote a file
    /// outside it. The diff tab beside the chat shows that patch (``AgentPaneDiffPatch``).
    case diffPatch(AgentPaneDiffPatch, cwd: String?, toggle: Bool)
    /// The header's Preview (`pane.action {id: "preview", url, mode}`): toggles or opens a browser tab
    /// beside the chat on `url`, the local page its last turn started or mentioned. A loopback
    /// address only; a click that closes the open preview may name none.
    case preview(url: String?, toggle: Bool)
    /// The header's right-click menu saved the quick actions (`pane.setQuickActions
    /// {quickActions}`): the App writes them into `agent-pane/layout.json`.
    case setQuickActions([AgentPaneQuickAction])
    /// The chat tab's state the header's menu labels read: `{pinned}`; `refresh` (a turn ended)
    /// asks for the chat folder's pull request again.
    /// `terminalSwitch`: also answer whether the chat is half of a terminal and chat pair (its "..." asks as it
    /// opens, and once as the chat loads; never on a hover, since that answer walks every machine's agents).
    case tabState(refresh: Bool, terminalSwitch: Bool = false)
    /// `pane.tabRowTools {width, need?}`: the chat header's tools take `width` CSS pixels at the trailing
    /// end of the pane's tab row (``AgentPaneTabRow``), 0 when the page draws none there; `need` is that width less
    /// what takes only the row's leftover room, what decides whether the pane offers the row.
    case tabRowTools(width: Double, need: Double? = nil)
    /// The current page-owned Session Info model, or its withdrawal.
    case sessionInfo(AgentPaneSessionInfoModel?)
    /// `pane.sessionInfo.overlays {rects}`: the page's open popups (viewport CSS pixels), which the
    /// natively drawn Session Info steps behind; empty when none shows.
    case sessionInfoOverlays([AgentPaneSessionInfoOverlay])
    /// `pane.sessionInfo.pinch {scale, left, top}`: the page's trackpad pinch, which the natively
    /// drawn Session Info zooms and pans with (``AgentPaneSessionInfoPinch``).
    case sessionInfoPinch(AgentPaneSessionInfoPinch)
    /// `pane.toastAvoidance {rects}`: the page's bottom stack (viewport CSS pixels), which the
    /// window's toasts rest above; nil when the page has none (AgentPaneView+ToastAvoidance.swift).
    case toastAvoidance(AgentPaneSessionInfoOverlay?)
    /// `pane.toast {message, tone, group}`: feedback the page shows as the app's native toast, so it
    /// takes the picked toast style (Lawrence 2026-11-13); `group` is its kind (Don't Show Again hides it).
    case toast(message: String, isError: Bool, group: String?)
    /// `pane.glass {surfaces, zoom}`: the page's floating glass the App draws under the page
    /// (``AgentPaneHostGlass``), measured at the page zoom `zoom`; empty when none shows.
    case hostGlass([AgentPaneHostGlassSurface])
    /// Copies a native Session Info menu item through the platform clipboard.
    case copyText(String)
    /// `pane.tabRowTools.set {tools}`: declarative native controls for the shared tab row.
    case tabRowToolsSet([PaneTabRowTool])
    /// `customizations.menu {point}`: the chat's Customize button under the composer
    /// (experiments.composerCustomizer) pops the app's Customizations menu at `point`, CSS px.
    case customizationsMenu(x: Double, y: Double)
    /// `pane.tabRowTools.openMenu {id, menuItemId?}`: opens a native page menu for palette expansion.
    case tabRowToolsOpenMenu(id: String, menuItemID: String?)
    /// New side chat: open the fork `sessionId` the page just made beside this chat.
    /// `splitRight`: `/side`'s side chat, always a new split right of the chat (#38042).
    case sideChat(String, splitRight: Bool = false)
    /// A chat this one made (a fork, a Continue In…), opened at a destination of its own: a tab,
    /// a split, a new workspace or a new window (`placement`; none is a tab).
    case chatTab(String, AgentForkDestination)
    /// `chat.attention.open {tabId}`: Needs you went to a marked tab.
    case attentionOpen(String)
    /// `chat.subagentPane {subagent, focus}`: this chat's subagent in an agent pane of its own,
    /// right of the chat (``AgentSubagentPanes``); `focus` moves keyboard focus to it. `mark`: the
    /// harness whose mark its row draws, nil for the subagent mark (``SubagentTabTitles/icon(ofTab:)``).
    case subagentPane(String, focus: Bool, title: String? = nil, tone: Int? = nil, mark: String? = nil)
    /// `chat.subagentShown {subagent?, title?, state?, sinceMs?, model?}`: a pane opened on a subagent
    /// now shows that subagent (named `title`, in state `facts`), or its chat again (no subagent): its
    /// tab's name and hover card follow (``SubagentTabTitles``).
    case subagentShown(String?, title: String?, tone: Int? = nil, facts: SubagentTabFacts? = nil, mark: String? = nil)
    /// `chat.subagentBack`: a pane opened on a subagent goes back to the chat: the chat tab that
    /// opened it takes focus and this tab closes (``AgentSubagentPanes/opener(ofTab:resolve:)``).
    case subagentBack
    /// A started chat's New Chat Here: a new chat in that folder, in a tab of its own.
    case newChatHere(String)
    /// The page reports whether repository checkpoint actions are available so
    /// native palette actions can stay capability-gated with the pane.
    case checkpointAvailability(Bool)
    /// `pane.composerFilled {filled}`: the composer came to hold something, or nothing (text or
    /// chips). Toggle Terminal and Chat reads it without a page call (``AgentPaneView/toggleDraftFilled``).
    case composerFilled(Bool)
    /// `pane.commandAvailability`: the page commands the native palette may run in this chat now
    /// (``AgentPageCommand``); the palette greys out the others.
    case commandAvailability([String])
    /// `pane.painted`: the document drew its first frame after the handshake
    /// (once per document). `fromKeptTail` is the page's own account of what it
    /// drew there: a chat it took from a kept tail (tailCache.ts), which is
    /// already on screen in that frame, or a chat read cold, which the pane's
    /// loading state fades in. An older page says nothing, which means cold.
    /// `settled` (`pane.painted {settled: true}`, hq#9655 stage 1): that frame is
    /// the chat's settled view (the daemon's `_acpmux/attach {settled: true}`
    /// snapshot), the chat as it stands, so the pane's hold ends on it at once.
    /// Absent (an older page, or a page's fallback paths) means as before.
    /// `copy` (`pane.painted {copy: true}`, chatSnapshot/live.ts): the frame is the inert saved copy of the
    /// chat, drawn before the page's own app ran; the page's own paint reports again, without it.
    /// `newTabDrawn`: false while the lazy New Tab screen still draws null. Absent on older pages.
    case painted(fromKeptTail: Bool, settled: Bool, copy: Bool = false, live: Bool = false, newTabDrawn: Bool? = nil)
    /// `pane.renderFailed` (webviews PaneBoundary.tsx): the page's last error boundary caught a render error, so
    /// the document now draws nothing until its own retry reloads it. The pane covers it with its last frame at once
    /// (``AgentPaneView/pageRenderFailed()``) instead of showing the empty document through that wait.
    case renderFailed
    /// `pane.launchSettle {settledEpochMs, maxMovePx, element, shifts}` (webviews launchSettle.ts): once per chat
    /// document, what moved after its first paint. Forwarded as launch marks only
    /// (``AgentPaneLaunchTimings/layoutSettle(at:maxMovePx:element:shifts:)``).
    case launchSettle(settledAt: Date, maxMovePx: Double, element: String, shifts: Int)
    /// `pane.inputEchoed {echoedEpochMs}` (webviews launchInputEcho.ts): once per chat document while a launch
    /// harness reads the marks, the frame where the composer first drew a key the person typed. Forwarded as the
    /// launch mark `agent_pane.input_echoed` only (``AgentPaneLaunchTimings/inputEchoed(at:)``).
    case inputEchoed(at: Date)
    /// `pane.clientReady {ready}`: the page's acpmux client finished connecting (its handshake,
    /// machines and first chat list are in, and its page actions answer), or lost its connection.
    /// A prewarmed page serves a tab opening an existing chat only while it is ready
    /// (``AgentPaneModel/clientReady``): one still connecting would hold that open behind its list.
    case clientReady(Bool)
    /// The composer's mic: `dictation.toggle`, `.start`, `.stop`, `.cancel`,
    /// `dictation.openSettings` with `{permission}`, or `dictation.audio` with `{enabled}`.
    case dictation(AgentPaneDictationCommand)
    /// `dictation.handoff`: the mic, when `agentPane.dictationSource` names an app, sends that
    /// app's shortcut or starts macOS Dictation (``AgentPaneDictationHandoff``).
    case dictationHandoff
    /// `dictation.sources`: the dictation apps this Mac has, for the mic's menu.
    case dictationSources
    /// `file.open` with `{path, where}`: a changed file from the changes view,
    /// in a tab beside the agent or in the text editor.
    case openFile(path: String, target: AgentPaneFileTarget)
    /// `browser.open` with `{url}`: a turn's local web page (its preview
    /// card), in a browser tab of the pane. Only loopback http(s) pages
    /// (`URL.isAgentPanePreview`); anything else is unsupported.
    case openPreview(URL)
    /// The quick panel's page: Esc hides the panel, keeping its draft.
    case quickDismiss
    /// The quick panel's page: open its chat in the main window and hide
    /// the panel. `{sessionId}` is optional; without it the host uses the
    /// session the page last persisted.
    case quickOpenInWindow(sessionId: String?)
    /// The quick panel's page (Start Agent's Return): its chat started;
    /// hand the session to the sidebar in the background and hide the panel.
    case quickStartInBackground(AgentPaneQuickStart)
    /// The floating chat's page (cx-b9qi): `quick.setOnTop {onTop}` floats the
    /// panel over other windows or not; `quick.setCollapsed {collapsed}` folds it
    /// to its compact bar or opens it again.
    case quickSetOnTop(Bool)
    case quickSetCollapsed(Bool)
    /// `quick.floatingState`: the page, once loaded, reads the floating chat's state.
    case quickFloatingState
    /// `quick.context`: Include focused tab asks what the user is looking at in cmux.
    case quickContext
    /// `git.diff` or `git.status` with `{cwd, …}`: the changes view's reads of
    /// the session's repository, which the App runs on the session host.
    case git(AgentPaneGitRequest)
    /// `git.commit` or `git.push` with `{session_id, …, idempotency_key}`: the
    /// changes view's Commit and Push, which the App runs on the session host.
    case gitWrite(AgentPaneGitWrite)
    /// A git read or write whose params the bridge refused (no absolute
    /// `cwd`, an unknown scope); answered `native.invalid_request`.
    case invalidGit(String)
    /// Reads the selected local session's GitHub `origin` for Markdown reference links.
    case githubRepository(cwd: String)
    /// `turn.undo`: the edited-files card's host revert (AgentPaneTurnUndo.swift).
    case turnUndo(AgentPaneTurnUndo)
    /// `turn.undo` whose params break its contract; nothing is read or written.
    case invalidTurnUndo
    /// `git.stage` / `git.unstage` / `git.stageHunk` / `git.unstageHunk`: the Changes view's Stage
    /// and Unstage, of files or one hunk (AgentPaneGitStage.swift);
    /// nil when its params break the contract, and nothing runs.
    case gitStage(AgentPaneGitStage?)
    /// `git.pullRequest`: the Changes view's Create PR (AgentPaneGitPullRequest.swift); nil when its
    /// params break the contract, and nothing runs.
    case gitPullRequest(AgentPaneGitPullRequest?)
    /// `project.instructions`: the chat menu's Edit CLAUDE.md (AgentPaneProjectInstructions.swift);
    /// nil when its params break the contract.
    case projectInstructions(AgentPaneProjectInstructions?)
    /// `project.addFiles`: the chat menu's Add Files to Project (AgentPaneProjectFiles.swift), with the
    /// same `{cwd, name}`; nil when its params break the contract.
    case projectAddFiles(AgentPaneProjectInstructions?)
    /// `composer.capture` with `{mode}`: the composer's Attach Screenshot… or Attach Window…
    /// (AgentPaneCapture.swift).
    case composerCapture(mode: String?)
    /// What a reply links to: chips, images, the preview card's browsers (``AgentPaneReplyRequest``).
    case reply(AgentPaneReplyRequest)
    /// `pane.saveLog` (the ACP inspector's export) and `pane.saveFile` (a side panel document):
    /// text to save where the user picks (``AgentPaneSave``).
    case saveFile(AgentPaneSave)
    /// `pane.finishSound {kind}`: a short system sound for a finish the page marks (a turn, CI, a merge),
    /// fire and forget (``AgentPaneFinishSound``). The page sends it only when the person turned it on.
    case finishSound(AgentPaneFinishSound.Kind)
    /// `pane.showContextUsage`, `pane.showDictation` or `pane.setScrollToBottomOnSend` with
    /// `{show}`: a composer setting which the host writes to cmux.json at `path`.
    case composerSetting(path: [String], show: Bool)
    /// `pane.setDisplay {key, value}`: the ··· menu's Text & Width popover writes one `agentPane.display.*`
    /// key (``AgentPaneDisplaySetting/writablePath(_:)``); a null value removes it.
    /// `pane.setAttachmentView {view}` writes `agentPane.attachmentView` the same way (`inline`, `strip` or `both`),
    /// and `pane.setComposerRing {ring}` writes `agentPane.composerRing` (`context` or `planUsage`),
    /// and `pane.setDictationSource {source}` writes `agentPane.dictationSource`.
    case displaySetting(path: [String], value: JSONValue?)
    /// `tips.state`: read the feature tip records, keep one, or ask to show a tip
    /// (``AgentPaneFeatureTipRecords``).
    case featureTips(AgentPaneFeatureTipRequest)
    /// `pane.setRemoteControl {on}`: Session Info's Remote Control switch (``AgentPaneRemoteControl``),
    /// whether cmux on iPhone may open this Mac's chats. Only with the person's own click.
    case remoteControl(on: Bool)
    /// `pane.noticeAction {id}`: the button of a native notice the page draws (``AgentPaneNotice``),
    /// with the person's own click.
    case paneNoticeAction(id: String)
    /// `chat.toolCard.respond {id, action, value?}`: a click on a button of a tool card (``AgentPaneToolCard``),
    /// with what the person typed in its field.
    case toolCard(card: String, action: String, value: AgentPaneToolCard.Entered?)
    /// `chat.computerUsePreview {action}`: a click on the live preview card (``AgentPaneComputerUsePreview``).
    case computerUsePreview(AgentPaneComputerUsePreview.Action)
    /// `chat.upload {files: [{name, data}]}`: files the person dropped or pasted, for the chat's Cloud machine (``AgentPaneUpload``).
    case upload([AgentPaneUpload])
    case uploadStage(AgentPaneUploadStageRequest)
    /// `chat.upload.begin {..., sessionId, promptId, ticket}`: a file the page uploads at the
    /// person's Send, begun under that Send's ticket instead of a live gesture
    /// (``AgentPaneModel/beginSendUpload(_:ticket:)``).
    case uploadStageForSend(AgentPaneUploadStageRequest, AgentPaneUploadSendTicket)
    case unsupported(String)

    /// A shell mode request: a command can carry secrets and `shell.read` polls, so never logged.
    public var isShell: Bool {
        switch self {
        case .shellRun, .shellRead, .shellStop, .shellComplete: true
        default: false
        }
    }

    /// A tool card answer carrying what the person typed (a secret): never logged, even redacted.
    public var carriesEntered: Bool {
        if case .toolCard(_, _, .some) = self { return true }
        return false
    }

    /// An upload: the person's files, never logged.
    public var carriesFiles: Bool {
        if case .upload = self { return true }
        if case .uploadStage = self { return true }
        if case .uploadStageForSend = self { return true }
        return false
    }

    public static let maximumPacingFrames = 640
    /// Longest `tab.open` text kept; a command or address is far shorter.
    public static let maximumOpenTabText = 8192
    /// The page keeps about 2M characters of wire log; JSON escaping and
    /// multi-byte text can grow that, but not past this.
    public static let maximumLogBytes = 16 * 1024 * 1024

    public static let handlerName = "agentSession"

    /// A shell run's id as ``AgentPaneShell`` mints them.
    static func shellID(_ params: [String: Any]?) -> String? {
        guard let id = params?["id"] as? String, !id.isEmpty, id.utf8.count <= 64 else { return nil }
        return id
    }
}
