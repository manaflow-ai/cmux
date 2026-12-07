public import CmuxNextCloud
import CmuxNextDictation
public import CmuxNextDesign
public import CmuxNextSettings
public import Foundation

/// A request the page posts to `window.webkit.messageHandlers.agentSession`:
/// `{id, method, params}`. Only host-owned methods reach Swift; chat actions
/// run in the page against acpmux.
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
    /// `acpmux.restart {}`: the refusal card's Restart acpmux, after a handshake refused a daemon
    /// another binary runs on this app's socket (``AgentPaneHostError/daemonRefused(holder:socketPath:reason:executable:owner:)``
    /// with an owner): that daemon stops, keeping its sessions, and the page's next handshake
    /// starts this app's own. Only with a real gesture; answers `{stopped}`.
    case restartAcpmux
    /// The page switched to or created `sessionId`; the host keeps it so a
    /// reload or relaunch of the pane shows the same session.
    case persistSession(String)
    /// `chat.missing` with `{session, reason}`: the page says this tab's chat isn't available
    /// (`notListedAtOpen`, `leftListWhileShown`); the host logs it, so the views can be counted.
    case missingChat(session: String, reason: String)
    /// A new chat's typed text before it has a session (`chat.unsentDraft`, cx-z5vd): the App
    /// keeps it with the tab, so a relaunch opens the chat with it.
    case unsentDraft(String)
    /// The messages a person sent with Return while their Cloud start was still on its way
    /// (`chat.cloudStartQueue {text}`, Leo 2026-11-25: "playable vs fully installed... or just go"): the
    /// started chat's first prompt carries them after the start's own, so nothing waits on the machine.
    /// Empty text: none queued (a failed start put them back in the composer).
    case cloudStartQueue(String)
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
    /// `harness.update {id}`: the chat card's Update (cx-1mbnu): this Mac's acpmux runs that agent
    /// CLI's own update now and answers `{ok, version?, error?}`. `harness.update {ids}`: the model
    /// menus' Update all (Harness updates available): one click runs every listed agent's update in
    /// one acpmux call, answering `{results: [{id, ok, version?, error?}]}` (`each`). Only with a
    /// real gesture, which the one call spends once.
    case harnessUpdate(ids: [String], each: Bool)
    /// `harness.restart {}`: the card's Restart Chat: this chat's agent restarts on the installed
    /// version and resumes (after its turn); answers `{restarted, after_turn}`. Only with a gesture.
    case harnessRestart
    /// `account.add`: the local picker form adds a route through the unix socket, on a real gesture.
    case addAccount(AgentPaneAddAccount)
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
    /// The new tab page got its first user input (`newTab.touched`); a touched page is never recycled into the prewarm pool.
    case touched
    /// `newTab.viewShown {shown}`: the page left its New Tab view with no chat yet (a start), or came back to it (the start failed).
    case newTabViewShown(Bool)
    /// The page's New Tab context at once (`newTab.context`), before the handshake that waits for acpmux: a cold New Tab
    /// page draws its frame (layout, field, empty list) at first render (cx-0rpl.10).
    case newTabContext
    /// The app's Cloud pick (`newTab.cloudPick`): a chat page has no New Tab context, and its storage is not a New Tab
    /// page's, so its composer asks for Cloud's last pick here (cmux#53226).
    case newTabCloudPick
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
                   queued: Int? = nil, hasDraft: Bool? = nil, sessions: [String]? = nil, priority: String? = nil,
                   section: String? = nil)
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
    /// Share with Me on a teammate's Cloud machine's refused start (`machine.share.self`): the app
    /// grants the signed-in person chats there, after a real gesture (``AgentPaneMachineShare``).
    case shareMachineWithMe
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
    /// `chats.page {query?, cursor?, limit?}`: one page of the New Tab page's All chats list.
    case chatsPage(AgentPaneChatsQuery)
    /// `environment.list|save|remove`: the New Tab page's saved environments (``AgentPaneEnvironmentRequest``).
    case environment(AgentPaneEnvironmentRequest)
    /// `sandbox.run {task, agent?, key}`: a new chat's Sandboxed send (hq#3367): one task on a
    /// throwaway Cloud VM, answered with its receipt (``AgentPaneModel/onSandboxRun``). `key` names
    /// the page's send, so its retry after an unclear failure finds the same Run.
    case sandboxRun(task: String, agent: String?, key: String)
    /// `cloud.startChat {task, cwd, harness?, model?, key}`: a new chat's first send in Cloud (``AgentPaneCloudStart``).
    case cloudStartChat(AgentPaneCloudStart)
    /// `cloud.signIn {key}`: signs in, keeping the click for the Cloud start `key`; the page sends
    /// that start again as `cloud.startChat {..., signedIn: true}` while it still waits for it.
    case cloudSignIn(key: String)
    /// `cloud.setUp {key, action, family}`: the Set up Cloud card's button (Continue with ChatGPT, Set
    /// up Claude, Add an API key, Open Settings), on its click. Runs that way in, waits for a
    /// connection serving `family`, and keeps the click for the start `key` like `cloud.signIn`.
    /// With no `key` (the model picker's set up button, cmux#51731) it only runs that way in and waits: no start keeps the click.
    case cloudSetUp(key: String?, action: String, family: String, machine: String?, environment: String?)
    /// `cloud.setup.state`: per family a Cloud chat runs, whether a connection serves it now (``CloudSetup/served()``),
    /// so a new chat's model picker shows Connect before any send. A read: no gesture, no secret.
    case cloudSetupState(machine: String?, environment: String?)
    /// `cloud.connect {family}`: the picker's Connect row opens Settings > Cloud > Cloud models on its click.
    /// Unlike `cloud.setUp` it belongs to no start: it keeps no click and waits for nothing.
    case cloudConnect(family: String, machine: String?, environment: String?)
    /// `cloud.setupState`: the model picker's unscoped read of Cloud family readiness.
    case cloudPickerSetupState
    /// `cloud.signInCancel {expired?}`: the page stopped waiting on a `cloud.signIn` (it left Cloud,
    /// or its deadline passed); that sign-in keeps no click. `expired` also ends the browser sign-in.
    case cloudSignInCancel(expired: Bool)
    /// `cloud.plan.subscribe {plan}`: the pricing card's Subscribe (`pro` or `max`), on its click
    /// (``AgentPaneModel/subscribeToCloudPlan(_:)``).
    case cloudPlanSubscribe(plan: String)
    case cloudReservation(AgentPaneCloudReservationRequest)
    /// `cloud.repickChat {machine?, name?}`: another machine picked for a Cloud chat whose first send
    /// has not run (``AgentPaneCloudRepick``, ``AgentPaneModel/onCloudRepickChat``).
    case cloudRepickChat(AgentPaneCloudRepick)
    /// `cloud.answerStart {key, id, answer}`: the button the person clicked on a question a Cloud
    /// start asks in its card (``AgentPaneCloudAsks``).
    case cloudAnswerStart(AgentPaneCloudAnswer)
    /// `cloud.inference.consent {title, lines, agree, decline, value}`: the shared-data consent, asked in the
    /// app's own dialog (``AgentPaneInferenceConsent``, ``AgentPaneModel/onInferenceConsent``).
    case cloudInferenceConsent(AgentPaneInferenceConsent)
    /// `cloud.limit.ask {title, lines, upgrade?, credits?, later}`: a Cloud plan limit, asked in the app's own
    /// dialog with the ways to pay past it (``AgentPaneCloudLimitAsk``, ``AgentPaneModel/onCloudLimitAsk``).
    case cloudLimitAsk(AgentPaneCloudLimitAsk)
    /// `sandbox.state {wait?}`: this pane's Sandboxed send, for a page that reloaded while it ran
    /// (``AgentPaneSandboxRuns/state(wait:)``).
    case sandboxState(wait: Bool)
    /// `cloud.handoffTurn {sessionId}`: before a prompt that starts a turn of this pane's chat on a
    /// Cloud machine, the hand-off turn it names (``AgentPaneModel/onCloudHandoffTurn``, ``AgentPaneHandoffPrompt``).
    case cloudHandoffTurn(sessionId: String)
    /// `cloud.forkFirst {sessionId, permissionId, optionId, machine, clientKey}`: "Fork first" on a risky
    /// step's card in a Cloud chat (``AgentPaneForkFirst``, ``AgentPaneModel/onCloudForkFirst``).
    case cloudForkFirst(AgentPaneForkFirst)
    /// `cloudMachine.list|open|resume`: the account's Cloud machines in the environment picker (``AgentPaneCloudMachineRequest``).
    case cloudMachine(AgentPaneCloudMachineRequest)
    /// Cloud repository discovery and attachment, forwarded to the authenticated daemon.
    case cloudRepository(AgentPaneCloudRepositoryRequest)
    /// The new chat folder picker's GitHub section (``AgentPaneGitHubRequest``, ``AgentPaneModel/gitHub``).
    case gitHub(AgentPaneGitHubRequest)
    case cloudEnvironment(AgentPaneCloudEnvironmentRequest)
    /// The composer's Cloud options lists the snapshots a new Cloud chat may boot from (``AgentPaneCloudSnapshotRequest``).
    case cloudSnapshotList(AgentPaneCloudSnapshotRequest), cloudSpareWarm(AgentPaneCloudSpareWarmRequest)
    /// `cloud.folderEnv.read`: the names the chat's folder `.env` files set, for the Cloud options' variables (``AgentPaneCloudFolderEnvRequest``).
    case cloudFolderEnv(AgentPaneCloudFolderEnvRequest)
    /// Fork a Cloud machine as it is now and its latest completed transcript turn into one sibling.
    case tryAnotherApproach(AgentPaneTryAnotherApproach)
    /// A Cloud chat's whole-machine turn checkpoint, or a rewind to one (`cloud.turnCheckpoints`).
    case cloudTurnRewind(AgentPaneCloudTurnRewind)
    /// Sources > Add Folder on a Cloud chat (`cloud.folder.add`, ``AgentPaneModel/onCloudFolderAdd``).
    case cloudFolderAdd
    /// The new-tab omnibar invoked a host-owned action id.
    case appAction(String)
    /// The chat header's tools and "..." menu: run app action `id` (one of
    /// ``AgentPaneModel/headerActions``) on this chat's tab, a split in `cwd`
    /// when given. `toggle` (a quick action's `mode: "toggle"`, acpmux
    /// header/quickActions.ts) closes the split this tab's button opened
    /// when it is still there, else opens one.
    case paneAction(String, cwd: String? = nil, toggle: Bool = false)
    /// Moves the current chat to one of the eligible Cloud machines advertised by `pane.tabState`.
    /// The host validates the id against its live target list before dispatching the existing
    /// `cloudMove` action, so the page cannot target an arbitrary machine. `session` is the chat
    /// whose title menu offered the move: the host moves the tab only while it still shows it.
    case moveToMachine(String, session: String)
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
    /// `newTab.toolbarMenu {button, x, y, width, height}`: trailing New Tab omnibar menu buttons
    /// (Extensions, Browser Profile, More) open their native menus anchored to the clicked button's CSS rect.
    case newTabToolbarMenu(button: AgentPaneNewTabToolbarButton, x: Double, y: Double, width: Double, height: Double)
    /// `pane.tabRowTools.openMenu {id, menuItemId?}`: opens a native page menu for palette expansion.
    case tabRowToolsOpenMenu(id: String, menuItemID: String?)
    /// `/btw <question>` asks acpmux for one bounded inline side answer.
    case btwInline(question: String, sessionId: String)
    /// New side chat: open the fork `sessionId` the page just made beside this chat.
    /// `splitRight`: `/side`'s side chat, always a new split right of the chat (#38042).
    case sideChat(String, splitRight: Bool = false)
    /// A chat this one made (a fork, a Continue In…), opened at a destination of its own: a tab,
    /// a split, a new workspace or a new window (`placement`; none is a tab).
    case chatTab(String, AgentForkDestination)
    /// `chat.offer.open {sessionId, sender?}`: the person opened a session the chat shows (a
    /// sub-session its agent started, the session that started it, with `sender` the chat that sent
    /// it a message): its tab, else one beside this chat, focused (``AgentPaneOfferOpen``).
    case offerOpen(String, sender: Bool)
    /// `chat.asks.open {sessionId, where?, turnId?, ask?}`: Needs you went to another chat's ask: on
    /// this chat's right by default, else the workspace whose tab shows it or a new workspace, as the
    /// person picked; never this chat replaced in place. The pane that shows it scrolls to `turnId`
    /// and starts Ask about this with `ask` (``AgentPaneAskThere``, ``AgentPaneAskOpen``).
    case asksOpen(String, AgentPaneAskPlace, AgentPaneAskThere)
    /// `chat.attention.open {tabId}`: Needs you went to a marked tab.
    case attentionOpen(String)
    /// `chat.asks.answer {sessionId, permissionId, optionId}`: the home's inbox answered another
    /// chat's ask in place, with that ask's allow once or deny once (``AgentPaneAskAnswer``).
    case asksAnswer(AgentPaneAskAnswer)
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
    /// `chat.processTerminal {toolCallId}`: the background process this chat's tool call started,
    /// in a read-only terminal tab beside the chat (``AgentPaneProcessViewer``).
    case processTerminal(toolCall: String)
    /// A started chat's New Chat Here: a new chat in that folder, in a tab of its own.
    case newChatHere(String)
    /// The page reports whether repository checkpoint actions are available so native palette actions can stay capability-gated with the pane.
    case checkpointAvailability(Bool)
    /// `pane.composerFilled {filled}`: the composer came to hold something, or nothing (text or
    /// chips). Toggle Terminal and Chat reads it without a page call (``AgentPaneView/toggleDraftFilled``).
    case composerFilled(Bool)
    /// `pane.commandAvailability`: the page commands the native palette may run in this chat now (``AgentPageCommand``); the palette greys out the others.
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
    case painted(fromKeptTail: Bool, settled: Bool, copy: Bool = false, live: Bool = false, newTabDrawn: Bool? = nil, boot: Bool = false)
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
    /// `externalAccess.openSettings {kind}`: open the local Privacy & Security destination after a real click.
    case externalAccessOpenSettings(AgentPaneExternalAccessKind)
    /// `dictation.recording.upload {path}`: send a long recording the host gave the page to the
    /// machine the chat runs on (``AgentPaneDictationUpload``).
    case dictationRecordingUpload(path: String)
    /// `dictation.recording.cancel {path}`: the chip's ×; the upload of `path` running now stops.
    case dictationRecordingCancel(path: String)
    /// `file.open` with `{path, where}`: a changed file from the changes view,
    /// in a tab beside the agent or in the text editor.
    case openFile(path: String, target: AgentPaneFileTarget)
    /// `browser.open` with `{url}`: a turn's local web page (its preview
    /// card), in a browser tab of the pane. Only loopback http(s) pages
    /// (`URL.isAgentPanePreview`); anything else is unsupported.
    case openPreview(URL)
    /// `cloud.preview.open {port}`: open the authenticated Cloud preview for this chat's machine.
    case openCloudPreview(port: Int)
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
    /// `transport.open`: open the host's acpmux socket named by the last handshake
    /// (``AgentPaneTransport``); answers `{connection}` once it is open.
    case transportOpen
    /// `transport.send` with `{connection, frames}`: page frames for the host's socket, checked
    /// against ``AcpmuxPaneMethods``.
    case transportSend(connection: Int, frames: [String])
    /// `transport.close` with `{connection}`.
    case transportClose(connection: Int)
    /// `transport.ack` with `{connection, seq, inputPending}`: the page applied push `seq`
    /// (``AgentPaneTransport/acked(connection:seq:inputPending:)``); the host sends the next one.
    case transportAck(connection: Int, seq: Int, inputPending: Bool)
    /// `transport.gesture {intent}`: reserve the user's current gesture for one pick sent later (a
    /// pick held behind a harness switch); answers `{ticket}`. Nil intent: the params break the
    /// contract (``AgentPaneGestureIntent``); then `method` is the intent's, if any, and `refusal`
    /// why, for the app log (``AgentPaneRefusalLog``).
    case transportGesture(AgentPaneGestureIntent?, method: String? = nil, refusal: String? = nil)
    /// `transport.gesture.release`: drop every ticket (the page's harness switch ended or failed).
    case transportGestureRelease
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

    /// Most frames in one `transport.send` (the page sends what one task wrote).
    public static let maximumSendFrames = 4096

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

    /// A transport request: frequent and carrying chat content, so never logged with its values.
    public var isTransport: Bool {
        switch self {
        case .transportOpen, .transportSend, .transportClose, .transportAck, .transportGesture, .transportGestureRelease: true
        default: false
        }
    }

    public static let maximumPacingFrames = 640
    /// Longest `tab.open` text kept; a command or address is far shorter.
    public static let maximumOpenTabText = 8192
    /// Longest `sandbox.run` task: the Run API's own cap (web/services/runs/model.ts).
    public static let maximumSandboxTask = 16_000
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

/// Trailing omnibar buttons on the New Tab page that open native App menus.
public nonisolated enum AgentPaneNewTabToolbarButton: String, Equatable, Sendable {
    case extensions
    case profile
    case more
}
