#if os(iOS) && DEBUG
import CmuxAgentQuestion
import CmuxMobileAgentChat
import CmuxMobileAgentChat
import CmuxMobileChief
import CmuxMobileDesign
import CmuxMobileFeed
import CmuxMobileLive
import CmuxMobileModel
import CmuxMobileTerminal
import CmuxMobileTransport
import CmuxMobileWorkspaces
import QuartzCore
import SwiftUI
import UIKit
import OSLog

private let demoLog = Logger(subsystem: "dev.cmux.mobile", category: "demo")

/// DEBUG-only scripted choreography for simulator recordings (`-cmux-mobile-demo <name>`).
/// Drawer drags feed synthetic finger positions, one per display frame, into
/// the container's real tracking path (`beginTracking` / `track` /
/// `endTracking`), so the recorded motion is the production pan code minus the
/// recognizer. The pauses below pace the recording; they are not synchronization.
@MainActor
struct DemoDriver {
    let shell: ShellModel

    /// The demos `run(_:)` knows.
    nonisolated static let names: Set<String> = Set(["tailscale-fallback", "tailscale-tour", "ws-agent-idle", "ws-browser-idle", "drawer", "settings", "settings-bottom", "settings-middle", "states", "retry-workspaces", "retry-first-launch", "retry-first-launch-offline", "retry-first-launch-failed", "retry-refresh-failed", "retry-feed", "retry-terminal", "chief-no-mac", "chief-unavailable", "chief-empty", "editor", "rubber", "workspaces", "workspaces-reopen", "workspaces-empty-groups", "new-message-many", "chief", "chief-parity", "chief-open", "chief-relink", "chief-bench", "chief-videos", "chief-videos-tour", "chief-settings", "live", "workspace-new", "inline-composer", "connect-mac", "connect-mac-no-account", "connect-mac-elsewhere", "relay-only", "approve", "disclosure-chat", "short-first-page-chat", "kbd-chat", "instant-send", "offline-send", "kbd-tab", "kbd-new", "kbd-feed", "kbd-empty", "kbd-chat-empty", "ws-terminal-idle", "ws-terminal-reattach", "ws-terminal-composer", "ws-terminal-kbd-toggles", "ws-terminal-armed", "large-preview", "large-preview-low-space", "voice-chat", "voice-terminal", "workspace-open-top-left", "new-message", "new-message-mac-only", "new-message-forward", "chief-pushed", "live-terminal", "chief-list", "chief-list-placed", "chief-list-cloud-only", "retry-feed-empty", "retry-feed-filtered-empty", "retry-feed-connecting", "retry-feed-offline", "retry-first-launch-handoff", "tab-chip-menu", "terminal-bench", "review-terminal"]).union(feedClosedTabsNames).union(edgeSwipeNames).union(offlineReasonNames).union(pageNoticeNames).union(updatingToastNames).union(linkNoticeNames).union(macRefusalNames).union(chiefWithoutMacNames).union(workspaceSubtitleNames)

    func run(_ name: String) async {
        try? await Task.sleep(for: .seconds(1.2))
        if name.hasPrefix("retry-") {
            // Public capture fixtures contain no person's name or machine name.
            shell.store.teams = shell.store.teams.enumerated().map { index, team in
                var team = team
                team.name = "Demo Team \(index + 1)"
                team.macs = team.macs.enumerated().map { index, mac in
                    var mac = mac
                    mac.name = "Demo Mac \(index + 1)"
                    return mac
                }
                return team
            }
        }
        switch name {
        case "drawer": await drawer()
        case "settings": await settings()
        case "settings-bottom": await settingsScrolled(to: "bottom")
        case "settings-middle": await settingsScrolled(to: "appearance")
        case "states": await states()
        case "retry-workspaces":
            // Nothing cached: the error page (cached rows would stay, CMUX-49).
            shell.tab = .workspaces
            shell.store.workspaces = []
            shell.store.teams = shell.store.teams.map { var team = $0; team.macs = []; return team }
            shell.store.teamDataState = .failed
        // CMUX-49: the launch states (`retry-` names: public captures, no real names).
        // A first launch (nothing cached) loading, waiting offline, or failed; and a
        // cached list whose refresh failed (the rows stay, marked last known).
        case "retry-first-launch", "retry-first-launch-offline", "retry-first-launch-failed":
            shell.tab = .workspaces
            shell.store.workspaces = []
            shell.store.teams = shell.store.teams.map { var team = $0; team.macs = []; return team }
            shell.store.isOffline = name != "retry-first-launch"
            shell.store.teamDataState = name == "retry-first-launch-failed" ? .failed : .loading
        case "retry-refresh-failed":
            shell.tab = .workspaces
            shell.store.teamDataState = .failed
        // The first-load hand-off (#48907, #48947; WorkspacesLaunchStatesUITests): the team loads,
        // then the Macs are known and their lists still on the way, then an offline Mac's line, then
        // the rows, 2.5 s each, so the placeholder rows must stay on screen from the first phase to the rows.
        case "retry-first-launch-handoff":
            shell.tab = .workspaces
            let store = shell.store
            let teams = store.teams, rows = store.workspaces
            store.workspaces = []
            store.teams = teams.map { var team = $0; team.macs = []; return team }
            store.isOffline = false
            store.teamDataState = .loading
            LaunchBandMeter.note("team-loading")
            try? await Task.sleep(for: .seconds(2.5))
            let macIDs = teams.flatMap(\.macs).map(\.id)
            store.accountMacCount = macIDs.count
            for id in macIDs {
                var machine = MacDataMachine()
                machine.handle(.connecting)
                store.macData[id] = machine
            }
            store.tracksMacData = true
            store.teams = teams
            store.teamDataState = .loaded
            LaunchBandMeter.note("macs-known")
            try? await Task.sleep(for: .seconds(2.5))
            // The Mac line (#48947): an offline Mac's rows arrive first, folded under its line, while
            // the online Mac's list still loads, so the list's own loading rows take over from the page's.
            let offline = Set(teams.flatMap(\.macs).filter { !$0.isOnline }.map(\.id))
            store.workspaces = rows.filter { offline.contains($0.macID) }
            LaunchBandMeter.note("mac-line")
            try? await Task.sleep(for: .seconds(2.5))
            store.workspaces = rows
            LaunchBandMeter.note("rows")
            for id in macIDs {
                store.macData[id]?.handle(.received(count: rows.filter { $0.macID == id }.count))
            }
        case "retry-feed":
            shell.showFeedForDemo()
            // A failed real refresh is the fixture; no private connection is used.
            FeedStore.shared.actions = nil
            FeedStore.shared.setRefreshErrorForDemo()
        // The Feed's other states, each from one launch argument (a shots step renders them
        // without reaching them live): nothing yet, nothing for the filter, waiting for the Mac,
        // and the phone offline with the events it kept.
        case "retry-feed-empty", "retry-feed-filtered-empty", "retry-feed-connecting":
            shell.showFeedForDemo()
            FeedStore.shared.actions = nil
            FeedStore.shared.replaceAll([])
            if name == "retry-feed-filtered-empty" { FeedStore.shared.filter = .errors }
            FeedStore.shared.syncState = name == "retry-feed-connecting" ? .connecting : .live
        case "retry-feed-offline":
            shell.showFeedForDemo()
            FeedStore.shared.actions = nil
            shell.store.isOffline = true
        case "chief-no-mac":
            // The Chief tab with no Mac in the team: the top toast says to connect one, with Set Up.
            shell.store.teams = shell.store.teams.map { team in
                var team = team
                team.macs = []
                return team
            }
            shell.tab = .chief
        case "chief-unavailable":
            // A linked Mac whose Chief is not started: the conversation stays, the top toast says why,
            // with Try Again (the live app's own words, ``ChiefDaemonBackend/notStarted``).
            let session = ChiefSources.shared.mac
            session.use(ChiefOfflineBackend(reason: ChiefDaemonBackend.notStarted))
            session.reconnect = { [weak session] in
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(1.5))
                    session?.status = ChiefDaemonBackend.notStarted
                }
            }
            session.status = ChiefDaemonBackend.notStarted
            shell.tab = .chief
        case "chief-empty":
            // A Chief nobody has written to yet (a new account's): the conversation's start line and
            // the message box, with no keyboard raised over the tab bar.
            ChiefSources.shared.mac.use(ChiefMockBackend(quiet: true))
            shell.tab = .chief
        case "tailscale-fallback":
            // Tailscale only with Fall back to WireGuard: Tailscale is off, the Mac still connects.
            shell.settings.transport = .tailscale
            shell.settings.tailscaleFallback = true
            shell.settingsPath = [.transport]
            shell.tab = .settings
        case "tailscale-tour":
            // The What's New clip: Settings > Transport switches from WireGuard to Tailscale only,
            // shows whether Tailscale is connected, then turns on Fall back to WireGuard.
            shell.settings.transport = .wireguard
            shell.settings.tailscaleFallback = false
            shell.settingsPath = [.transport]
            shell.tab = .settings
            await pause(1.5)
            shell.settings.transport = .tailscale
            await pause(2.5)
            shell.settings.tailscaleFallback = true
            await pause(2)
        case "retry-terminal":
            shell.terminalTabs.mockDataEnabled = false
            shell.store.requestOpen(tabID: "t-zsh", in: "ws-cmux")
            shell.tab = .workspaces
            if let workspace = shell.store.workspace(id: "ws-cmux") { shell.workspacesPath = [workspace] }
        case "editor": await editor()
        case "rubber": await rubber()
        case "workspaces": await workspaces()
        case "workspaces-reopen": await workspacesReopen()
        case "workspaces-empty-groups": await workspacesEmptyGroups()
        case "workspace-open-top-left": await workspaceOpenTopLeft()
        case "chief": await chief()
        case "chief-parity": await chiefParity()
        case "chief-settings": await chiefSettings()
        case "call-scope": await callScope()
        case "call-scope-home":
            ChiefSources.shared.showDemoCloudChief(named: "Atlas")
            shell.tab = .chief
        case "chief-pushed":
            // The Mac Chief's conversation pushed over the Chief tab's root (a Cloud Chief "Atlas" is the
            // default, so the Mac's is not the root), for the back swipe (ComposerBackSwipeUITests).
            ChiefSources.shared.showDemoCloudChief(named: "Atlas")
            shell.tab = .chief
            await pause(1.5)
            shell.openInChief(.chief(.mac))
        case "new-message-forward":
            // A11: Forward from a Chief's select mode opens Home's New Message with the draft
            // (the conversation's own select and Forward paths, driven by its lab verbs).
            ChiefSources.shared.showDemoCloudChief(named: "Atlas", brains: true)
            ChiefSources.shared.mac.macName = "Mac Studio"
            MacHomeFeed.shared.seedNewMessageRows(macID: "mac-studio", macChief: ChiefSources.shared.mac.conversationID)
            shell.tab = .chief
            shell.openInChief(.chief(.cloud))
            await pause(2.5)
            _ = ChiefDemoHook.shared.lab("select theirs")
            await pause(0.8)
            _ = ChiefDemoHook.shared.lab("forward")
        case "new-message", "new-message-mac-only", "new-message-many":
            // New Message (verify/new-message): a Cloud Chief (unless Mac-only), the Mac's Chiefs and
            // conversations, and the demo team; real touches open the sheet from the Chief tab's "…" menu.
            // -many: 26 more Mac Chiefs, so the list scrolls under To: and the message bar.
            // The Cloud Chief is the main Chief, the Chief tab's root under the sheet: the Mac's Chief is
            // then another Chief, whose conversation shows under To: (the main Chief's keeps a blank page).
            if name != "new-message-mac-only" { ChiefSources.shared.showDemoCloudChief(named: "Atlas", brains: true) }
            ChiefSources.shared.mac.macName = "Mac Studio"
            // The Mac Chief's row is its session's conversation, as on a real Mac's list.
            MacHomeFeed.shared.seedNewMessageRows(macID: "mac-studio", macChief: ChiefSources.shared.mac.conversationID,
                                                  moreChiefs: name == "new-message-many" ? 26 : 0)
            shell.tab = .chief
        case "chief-list", "chief-list-placed", "chief-list-cloud-only":
            // One Chief list (CmuxChiefList): the Mac's Chiefs and every Cloud Chief, tagged and with Main as the
            // Mac's Home has them. -placed: the Chief on a paired server is the open one (Main · its server).
            // -cloud-only: no Mac, so the default Cloud Chief is Main.
            let chiefs: [(name: String, isDefault: Bool, server: String?)] = [
                ("Atlas", true, nil), ("Ops", false, nil), ("Chief (Mac mini)", false, "cmux20"),
            ]
            ChiefSources.shared.showDemoCloudChiefs(chiefs, open: name == "chief-list-placed" ? 2 : 0)
            if name != "chief-list-cloud-only" {
                ChiefSources.shared.mac.macName = "Mac Studio"
                MacHomeFeed.shared.seedNewMessageRows(macID: "mac-studio", macChief: ChiefSources.shared.mac.conversationID)
            }
            shell.tab = .chief
        case "chief-open":
            // Opens Chief (the Chief tab's root) and leaves it to real touches (verify/imsg-parity.sh).
            shell.tab = .chief
        case "chief-relink":
            // Chief on a Mac whose link is new each time the app comes back (ChiefReturnKeepsPlaceUITests).
            ChiefSources.shared.mac.showDemoRelinkOnReturn(mac: "demo-relink")
            shell.tab = .chief
        case "chief-bench":
            // The conversation bench (verify/chief-bench.md). Chief's conversation is the Chief
            // tab's root, so the bench waits on Workspaces and the runner shows the Chief tab when
            // the UI test asks: the first time builds the screen (launched with
            // `-cmux-mobile-tab workspaces`, the app has not built it yet), later ones show the
            // one the tab kept.
            shell.tab = .workspaces
            ChiefBenchRunner.shared.start(
                open: { [shell] in shell.tab = .chief },
                close: { [shell] in shell.tab = .workspaces }
            )
        case "chief-videos":
            // Chief with sample videos in the photo library (ChiefVideoUITests): the app asks for
            // Photos access (the test answers Full or Limited), then saves its samples once.
            shell.tab = .chief
            let status = await DemoVideoSeed.seed()
            mark("video seed \(status.rawValue)")
        case "chief-videos-tour": await chiefVideosTour()
        case "ws-terminal": await workspaceTerminal()
        case "ws-terminal-idle", "ws-agent-idle", "ws-browser-idle":
            // A tab of a workspace, as the app shows it (TabsKit chrome), and nothing scripted after:
            // the zsh tab, the Claude session or the browser tab (setup's intro screenshots).
            let tab = ["ws-agent-idle": "t-claude", "ws-browser-idle": "t-docs"][name] ?? "t-zsh"
            // CMUX_MOBILE_DEMO_TERMINAL_THEME=light: a Mac whose Ghostty theme is light (GitHub Light's
            // colors), so the light pictures show a light terminal.
            if ProcessInfo.processInfo.environment["CMUX_MOBILE_DEMO_TERMINAL_THEME"] == "light",
               let ws = shell.store.workspace(id: "ws-cmux") {
                let background = "#ffffff", foreground = "#1f2328"
                let palette = ["#24292f", "#cf222e", "#116329", "#4d2d00", "#0969da", "#8250df", "#1b7c83", "#6e7781",
                               "#57606a", "#a40e26", "#1a7f37", "#633c01", "#218bff", "#a475f9", "#3192aa", "#8c959f"]
                CmuxMobileTerminalThemes.shared.apply(CmuxMobileMacAppearance(
                    theme: .init(background: background, foreground: foreground, palette: palette),
                    terminal: ["background = \(background)", "foreground = \(foreground)"]
                        + palette.enumerated().map { "palette = \($0.offset)=\($0.element)" }), macID: ws.macID)
            }
            if name == "ws-browser-idle", let w = shell.store.workspaces.firstIndex(where: { $0.id == "ws-cmux" }),
               let t = shell.store.workspaces[w].tabs.firstIndex(where: { $0.id == tab }) {
                // The page CMUX_MOBILE_DEMO_BROWSER_URL names (setup's intro screenshot shows
                // cmux.com, Aziz 2026-12-02), else a dev server on the Mac. CMUX_MOBILE_DEMO_BROWSER_QUERY
                // adds a query a fleet `shots` scene can't spell (it allows no `?`): `demo` holds
                // cmux.com's typed headline still, so the light and dark pictures say the same.
                let env = ProcessInfo.processInfo.environment
                var url = env["CMUX_MOBILE_DEMO_BROWSER_URL"].flatMap { URL(string: $0) }
                    ?? URL(string: "http://localhost:4321")
                if let query = env["CMUX_MOBILE_DEMO_BROWSER_QUERY"], let base = url,
                   var parts = URLComponents(url: base, resolvingAgainstBaseURL: false) {
                    parts.query = query
                    url = parts.url ?? base
                }
                let host = url?.host() ?? "localhost"
                shell.store.workspaces[w].tabs[t].title = host == "localhost" ? "Preview" : host
                shell.store.workspaces[w].tabs[t].subtitle = url?.port.map { "\(host):\($0)" } ?? host
                shell.store.workspaces[w].tabs[t].url = url
            }
            shell.store.requestOpen(tabID: tab, in: "ws-cmux")
            shell.tab = .workspaces
            await pause(1.0)
            if let ws = shell.store.workspace(id: "ws-cmux") { shell.workspacesPath = [ws] }
        case "ws-terminal-states": await terminalStates()
        case "ws-terminal-tabs": await terminalTabs()
        case "ws-terminal-reattach":
            // The zsh tab, attached, then its link drops and stays down past the
            // link's grace (`LinkNoticeGrace.delay`, 3.5 s): a reattach that is not a
            // blip. Its "Reconnecting to Demo Mac… · Retry" line shows in the
            // workspace's top toast; Retry ends it.
            shell.store.requestOpen(tabID: "t-zsh", in: "ws-cmux")
            shell.tab = .workspaces
            await pause(1.0)
            if let ws = shell.store.workspace(id: "ws-cmux") { shell.workspacesPath = [ws] }
            await pause(1.5)
            guard let model = shell.terminalTabs.model(forTabID: "t-zsh") else { return }
            await waitForDrop() // `CMUX_MOBILE_DEMO_DROP_AT` (DemoDriver+PageNotices.swift)
            model.demoConnection(.reattaching(mac: "Demo Mac"))
            model.reconnect = { [weak model] in model?.demoConnection(.attached) }
        case "ws-terminal-composer":
            // The zsh tab with a draft in the composer, for gallery captures
            // of its states: CMUX_MOBILE_DEMO_COMPOSER=short (one line),
            // long (nine lines: the field at its maximum, scrolled to the
            // caret), sending (a draft with attachments whose upload takes
            // CMUX_MOBILE_DEMO_UPLOAD_SECONDS each, default 2), or attachments
            // (three lines with two photos and a file in the tray, the default).
            // CMUX_MOBILE_DEMO_TERMINAL_THEME=light: its Mac sends a light terminal theme (Solarized
            // Light's background), so the page and its composer take the light look.
            shell.store.requestOpen(tabID: "t-zsh", in: "ws-cmux")
            shell.tab = .workspaces
            await pause(0.6)
            guard let ws = shell.store.workspace(id: "ws-cmux") else { return }
            if ProcessInfo.processInfo.environment["CMUX_MOBILE_DEMO_TERMINAL_THEME"] == "light" {
                let background = "#fdf6e3", foreground = "#586e75"
                CmuxMobileTerminalThemes.shared.apply(CmuxMobileMacAppearance(
                    theme: .init(background: background, foreground: foreground, palette: (0..<8).map { _ in foreground }),
                    terminal: ["background = \(background)", "foreground = \(foreground)"]), macID: ws.macID)
            }
            shell.workspacesPath = [ws]
            await pause(1.0)
            guard let model = shell.terminalTabs.model(forTabID: "t-zsh") else { return }
            switch ProcessInfo.processInfo.environment["CMUX_MOBILE_DEMO_COMPOSER"] {
            case "short":
                model.demoFillComposer("Run the tests again please", attachments: false)
            case "long":
                model.demoFillComposer((1...9).map { "Line \($0) of a longer message for the agent" }.joined(separator: "\n"), attachments: false)
            case "sending":
                // A draft with attachments whose upload takes a few seconds: the send button waits.
                model.demoSlowUploads(bytesPerSecond: Int(ProcessInfo.processInfo.environment["CMUX_MOBILE_DEMO_UPLOAD_BPS"] ?? "") ?? 24 << 10)
                model.demoFillComposer("Here is the log", attachments: true)
            case "uploads":
                // `CMUX_MOBILE_DEMO_ATTACH` (and its rate, size and failing names): the upload chips.
                model.demoFillComposer(ProcessInfo.processInfo.environment["CMUX_MOBILE_DEMO_ATTACH_TEXT"] ?? "", attachments: false)
                if let plan = DemoUploadPlan.fromEnvironment() { await model.demoAttach(plan) }
            default:
                model.demoFillComposer("Can you check why the build fails on the\nsecond step? The log is attached, and the\nscreenshots show the error dialog.", attachments: true)
            }
        case "ws-terminal-kbd-toggles": await workspaceTerminalKeyboardToggles()
        case "ws-terminal-armed":
            // The zsh tab with a draft in the composer and Control armed: the
            // Send button and an armed key, for screenshots of the key row.
            shell.store.requestOpen(tabID: "t-zsh", in: "ws-cmux")
            shell.tab = .workspaces
            await pause(0.6)
            guard let ws = shell.store.workspace(id: "ws-cmux") else { return }
            shell.workspacesPath = [ws]
            await pause(1.2)
            guard let model = shell.terminalTabs.model(forTabID: "t-zsh") else { return }
            model.toggleKeyboard()
            await pause(0.5)
            model.composerText = "ls -la"
            model.demoArm(.control)
        case "ws-terminal-card": await workspaceTerminalCard()
        case "tour-a": await tourHomeAndWorkspaces()
        case "tour-b": await tourFeedChatDiff()
        case "tour-c": await tourSettingsAndSidebar()
        case "onboarding": break  // driven by CmuxMobileOnboarding's script until the shell appears
        case "live": await live()
        case "live-terminal": await liveTerminal()
        case "review-terminal": await reviewTerminal()
        case _ where Self.shellOpenNames.contains(name): await shellOpen(name)
        case _ where Self.windowHomeNames.contains(name): await windowHome(name)
        case _ where Self.closedUnderYouNames.contains(name): await closedUnderYou(name)
        case _ where Self.navRouteNames.contains(name): await navRoute(name)
        case _ where Self.edgeSwipeNames.contains(name): await edgeSwipe(name)
        case _ where Self.workspaceSubtitleNames.contains(name): await workspaceSubtitle(name)
        case "terminal-bench": await terminalBench()
        case "approve": await approve()
        case "workspace-new": await workspaceNew()
        case "inline-composer": await inlineComposer()
        case "connect-mac": await connectMac()
        case "connect-mac-no-account":
            shell.store.accountMacCount = 0
            // Stay on the unregistered-Mac state for UI tests and captures.
            // No account Mac exists until connections are enabled on the Mac.
            for index in shell.store.teams.indices {
                shell.store.teams[index].macs = []
            }
            shell.tab = .workspaces
        case "connect-mac-elsewhere": await connectMacElsewhere()
        case "relay-only": await relayOnly()
        case "large-preview": largePreview()
        case "large-preview-low-space": largePreview(lowSpace: true)
        case _ where Self.filePreviewNames.contains(name): filePreview()
        // Keyboard verification (verify/keyboard.md): open a screen and leave
        // it to real touches.
        case "offline-send":
            AgentSessionDirectory.shared.makeSource = { summary in
                var summary = summary
                summary.name = "Queued draft"
                summary.macName = "Mac"
                summary.cwd = "~/project"
                return DisconnectedAgentSource(summary: summary)
            }
            shell.tab = .chief
            shell.chiefPath.append(AgentChatDestination(workspaceID: "ws-cmux", tabID: "t-claude"))
        case "disclosure-chat":
            // An idle chat with history: a prompt gets the short turn, whose tool group sits at
            // the bottom while the chat follows it (AgentDisclosureUITests).
            AgentSessionDirectory.shared.makeSource = { summary in
                var summary = summary
                summary.status = .idle
                return MockAgentSession(summary: summary, richFirstTurn: false, history: true)
            }
            shell.tab = .chief
            shell.chiefPath.append(AgentChatDestination(workspaceID: "ws-cmux", tabID: "t-claude"))
        case "short-first-page-chat":
            shortFirstPageChat()
        case "slow-history-chat":
            // An existing chat whose Mac answers 4 s late (AgentChatLoadingUITests): the chat
            // shows its loading state, never the new-chat screen, until the history lands.
            AgentSessionDirectory.shared.makeSource = { summary in
                var summary = summary
                summary.status = .idle
                return DelayedHistorySource(inner: MockAgentSession(summary: summary, richFirstTurn: false, history: true),
                                            delay: .seconds(4))
            }
            shell.tab = .chief
            shell.chiefPath.append(AgentChatDestination(workspaceID: "ws-cmux", tabID: "t-claude"))
        case "start-on-send":
            // An agent tab no one sent a message in (I28): the phone's first message starts its
            // chat on a scripted Mac (`CMUX_MOBILE_START_SCRIPT`: bound, home, above-home, offline, fail,
            // older), then the chat runs on the demo agent (AgentChatStartOnSendUITests).
            // `CMUX_MOBILE_DEMO_MAC_CATALOG` (the Mac's `_acpmux/harnesses` and `_acpmux/models`
            // replies): the composer's picker shows them before the first message
            // (AgentPickerEmptyTabUITests); `CMUX_MOBILE_START_TAB=t-codex` opens the Codex tab.
            let script = DemoStartScript(ProcessInfo.processInfo.environment["CMUX_MOBILE_START_SCRIPT"] ?? "bound")
            AgentSessionDirectory.shared.makeSource = { summary in script.source(for: summary) }
            shell.tab = .chief
            let codex = ProcessInfo.processInfo.environment["CMUX_MOBILE_START_TAB"] == "t-codex"
            shell.chiefPath.append(AgentChatDestination(workspaceID: codex ? "ws-web" : "ws-cmux", tabID: codex ? "t-codex" : "t-claude"))
        case "new-chat-workspaces":
            // The same agent tabs no one sent a message in, opened from the Workspaces list: each
            // workspace's agent page is a new chat ("What should Claude do?"; NewChatOpenShiftUITests).
            let script = DemoStartScript("bound")
            AgentSessionDirectory.shared.makeSource = { summary in script.source(for: summary) }
            shell.tab = .workspaces
        case "harness-switch":
            // What's New clip (2026-12-05-iphone-switch-agent-and-fork): an empty Claude Code tab on a
            // Mac that also offers Codex; its picker's pick of Codex's model makes Codex the chat's agent.
            let script = DemoStartScript("bound", catalog: DemoStartScript.twoAgentCatalog)
            AgentSessionDirectory.shared.makeSource = { summary in script.source(for: summary) }
            shell.tab = .chief
            shell.chiefPath.append(AgentChatDestination(workspaceID: "ws-cmux", tabID: "t-claude"))
            await pause(3.5)
            let macID = shell.store.workspace(id: "ws-cmux")?.macID ?? ""
            AgentSessionDirectory.shared.existingStore(id: "t-claude", macID: macID)?.setHarness("codex", model: "luna-2")
        case "instant-send":
            // A chat whose Mac records a message late (ChatInstantSendUITests): the message shows at
            // once, as on a live link (`AcpmuxSessionSource.show`), and the Mac's record takes its place
            // `CMUX_MOBILE_ECHO_DELAY` seconds later (default 1.5). `CMUX_MOBILE_ECHO`: `refuse`, the
            // Mac refuses the first send and it comes back to the composer (sent again, it goes);
            // `offline`, the link is down for the delay (the message waits, "Waiting for <Mac>…");
            // `timeout`, the link never comes back for the first send (it comes back to the
            // composer; sent again, it goes). `CMUX_MOBILE_ECHO_HISTORY=1`: a chat with turns
            // already (else an empty one).
            let environment = ProcessInfo.processInfo.environment
            let delay = Double(environment["CMUX_MOBILE_ECHO_DELAY"] ?? "") ?? 1.5
            let mode = SlowEchoAgentSource.Mode(rawValue: environment["CMUX_MOBILE_ECHO"] ?? "") ?? .late
            let history = environment["CMUX_MOBILE_ECHO_HISTORY"] == "1"
            AgentSessionDirectory.shared.makeSource = { summary in
                var summary = summary
                summary.status = .idle
                return SlowEchoAgentSource(inner: MockAgentSession(summary: summary, richFirstTurn: false, history: history),
                                           delay: .seconds(delay), mode: mode)
            }
            shell.tab = .chief
            shell.chiefPath.append(AgentChatDestination(workspaceID: "ws-cmux", tabID: "t-claude"))
        case "kbd-chat":
            shell.tab = .chief
            shell.chiefPath.append(AgentChatDestination(workspaceID: "ws-cmux", tabID: "t-claude"))
        case "kbd-tab":
            shell.store.requestOpen(tabID: "t-claude", in: "ws-cmux")
            shell.tab = .workspaces
            await pause(1.0)
            if let ws = shell.store.workspace(id: "ws-cmux") { shell.workspacesPath = [ws] }
        case "kbd-new":
            shell.tab = .workspaces
            if let ws = shell.creator.create(start: .agent("claude")) { shell.workspacesPath.append(ws) }
        case "kbd-empty", "kbd-chat-empty":
            // A session with no turns (the empty state), as a new workspace
            // shows before its first prompt.
            AgentSessionDirectory.shared.makeSource = { summary in
                MockAgentSession(summary: summary, richFirstTurn: summary.harness == "claude", history: false)
            }
            if name == "kbd-empty" {
                shell.tab = .workspaces
                await pause(1.0)
                if let ws = shell.creator.create(start: .agent("claude")) { shell.workspacesPath.append(ws) }
            } else {
                shell.tab = .chief
                shell.chiefPath.append(AgentChatDestination(workspaceID: "ws-cmux", tabID: "t-claude"))
            }
        case "kbd-feed":
            shell.showFeedForDemo()
        // Voice mode (with CMUX_MOBILE_VOICE_MODE_DEMO=1, the scripted Realtime link): an idle
        // chat with history, or a terminal with its composer open, for VoiceModeUITests to tap
        // the composer's voice button; its scripted prompt goes to the agent for real.
        case "voice-chat":
            AgentSessionDirectory.shared.makeSource = { summary in
                var summary = summary
                summary.status = .idle
                return MockAgentSession(summary: summary, richFirstTurn: false, history: true)
            }
            shell.tab = .chief
            shell.chiefPath.append(AgentChatDestination(workspaceID: "ws-cmux", tabID: "t-claude"))
        case "voice-terminal":
            // Codex running in the zsh tab: voice mode is offered only while an agent runs there.
            if let w = shell.store.workspaces.firstIndex(where: { $0.id == "ws-cmux" }),
               let t = shell.store.workspaces[w].tabs.firstIndex(where: { $0.id == "t-zsh" }) {
                shell.store.workspaces[w].tabs[t].harness = "codex"
            }
            shell.store.requestOpen(tabID: "t-zsh", in: "ws-cmux")
            shell.tab = .workspaces
            await pause(1.0)
            guard let ws = shell.store.workspace(id: "ws-cmux") else { return }
            shell.workspacesPath = [ws]
            await pause(1.2)
            shell.terminalTabs.model(forTabID: "t-zsh")?.toggleKeyboard()
        case "tab-chip-menu": await tabChipMenu()
        case "swipe-between-tabs": await swipeBetweenTabs()
        case _ where Self.feedClosedTabsNames.contains(name): await feedClosedTabs(name)
        case _ where Self.pageNoticeNames.contains(name): await pageNotice(name)
        case _ where Self.linkNoticeNames.contains(name): await linkNotice(name)
        case _ where Self.macRefusalNames.contains(name): await macRefusal(name)
        case _ where Self.updatingToastNames.contains(name): await updatingToast(name)
        case _ where Self.macStartingNames.contains(name): await macStarting(name)
        case _ where Self.offlineReasonNames.contains(name): await offlineReasons(name)
        case _ where Self.chiefWithoutMacNames.contains(name): await chiefWithoutMac(name)
        case _ where Self.pairingLaunchNames.contains(name): await pairingLaunch(name)
        default: break
        }
    }

    /// `ws-terminal-kbd-toggles` (KeyboardToggleInterruptUITests): the zsh
    /// tab, then the key row's keyboard key pressed again while the keyboard
    /// is still moving, both ways, at several intervals, as quick taps do. The
    /// keyboard-pin probe counts any frame where the composer jumps instead of
    /// riding the keyboard; `demo=done` marks the end.
    private func workspaceTerminalKeyboardToggles() async {
        shell.store.requestOpen(tabID: "t-zsh", in: "ws-cmux")
        shell.tab = .workspaces
        await pause(1.0)
        guard let ws = shell.store.workspace(id: "ws-cmux") else { return }
        shell.workspacesPath = [ws]
        await pause(2.0)
        guard let model = shell.terminalTabs.model(forTabID: "t-zsh") else { return }
        func toggle(_ label: String) {
            KeyboardPinTrace.note(label)
            model.toggleKeyboard()
        }
        /// Waits (at most 1 s) until the key row reads the keyboard as `shown`.
        func until(shown: Bool) async {
            for _ in 0 ..< 100 where model.keyboardVisible != shown { await pause(0.01) }
        }
        // A show starts when the composer takes focus, a SwiftUI update later than the press, so
        // a second press is timed from the keyboard's will-change notification. On iOS 27.2 a
        // show pressed away about 0.05 s after it is reversed by a hide posted outside any
        // animation; 0.1 s and later, inside one.
        let wills = KeyboardWillCounter()
        defer { wills.stop() }
        /// Presses the key and waits (at most 1 s) for the keyboard's will-change it causes.
        func press(_ label: String) async {
            let before = wills.count
            toggle(label)
            for _ in 0 ..< 100 where wills.count == before { await pause(0.01) }
        }
        /// Each pair starts from a settled keyboard in the state it names. A second press that
        /// came before a slow show began was taken as another show, and every later pair ran
        /// the other way round (a run that never reversed a show passed while one that did failed).
        func settle(shown: Bool) async {
            guard model.keyboardVisible != shown else { return }
            toggle(shown ? "settle-show" : "settle-hide")
            await until(shown: shown)
            await pause(1.5)
        }
        let intervals = [0.03, 0.05, 0.1, 0.15, 0.2, 0.3, 0.45]
        // Shown, then hide and show again before the hide ends.
        toggle("show")
        await pause(1.5)
        for interval in intervals {
            await settle(shown: true)
            await press("hide")
            await pause(interval)
            toggle("reshow")
            await pause(1.5)
        }
        // Hidden, then show and hide again before the show ends (timed from the show's start).
        for interval in intervals {
            await settle(shown: false)
            await press("show")
            await pause(interval)
            // A dismiss: the key row reads the keyboard as shown only from its will-show, about
            // 0.04 s after the will-change, and before that its key would show again.
            KeyboardPinTrace.note("rehide")
            model.hideKeyboard()
            await pause(1.5)
        }
        // Dismissed as the show begins (a tap on the field, then at once away): scheduled from the
        // show's own will-change, so a busy main thread after it cannot push the dismiss past the
        // window in which iOS 27.2 reverses the show outside any animation.
        for delay in [0.0, 0.02, 0.05] {
            await settle(shown: false)
            wills.after(next: delay) {
                KeyboardPinTrace.note("dismiss")
                model.hideKeyboard()
            }
            toggle("show")
            await pause(1.5)
            wills.cancel()
        }
        await settle(shown: false)
        // Three presses in a row.
        for _ in 0..<2 {
            toggle("burst")
            await pause(0.08)
        }
        toggle("burst")
        await pause(1.5)
        KeyboardPinTrace.note("done")
    }

    func pause(_ seconds: Double) async {
        try? await Task.sleep(for: .seconds(seconds))
    }

    /// A finger drag of `distance` points over `duration`, released with the
    /// finger's last-frame velocity (or `release`). Slow drags ease in and out;
    /// flicks accelerate and lift off while still moving, like a real swipe.
    private func drag(_ distance: CGFloat, duration: Double, release: CGFloat? = nil, flick: Bool = false) async {
        let sidebar = shell.sidebar
        sidebar.beginTracking()
        let frames = FrameClock()
        let start = await frames.next()
        var last: (t: Double, x: CGFloat) = (0, 0)
        var velocity: CGFloat = 0
        while true {
            let t = min((await frames.next() - start) / duration, 1)
            let x = flick ? distance * CGFloat(t * t) : distance * CGFloat(t * t * (3 - 2 * t))
            let elapsed = t * duration
            if elapsed > last.t { velocity = (x - last.x) / CGFloat(elapsed - last.t) }
            last = (elapsed, x)
            sidebar.track(translationX: x)
            if t >= 1 { break }
        }
        frames.stop()
        sidebar.endTracking(velocityX: release ?? velocity)
    }

    private func drawer() async {
        // Slow interactive open, released past the threshold with little velocity.
        await drag(240, duration: 0.7, release: 120)
        await pause(1.6)
        // Fast flick closed.
        await drag(-110, duration: 0.12, flick: true)
        await pause(1.2)
        // Toolbar button open.
        shell.sidebar.open()
        await pause(1.4)
        // Switch team: highlight moves, drawer closes, content crossfades.
        if let next = shell.store.teams.first(where: { $0.id != shell.store.activeTeamID }) {
            shell.switchTeam(to: next.id)
        }
        await pause(1.6)
        // Partial drag that does not reach the threshold springs back closed.
        await drag(90, duration: 0.5, release: 0)
        await pause(1.2)
        // Open on a fast short flick (velocity wins over distance).
        await drag(70, duration: 0.1, flick: true)
        await pause(1.4)
        // Close by tapping the card.
        shell.sidebar.close()
        await pause(1.2)
    }

    /// Live link with the default dial, then Settings → Transport → Relay
    /// only (Developer) switched on (as a tap would, through the same `UserDefaults` key
    /// the toggle is bound to), then back to Workspaces, where the Mac's
    /// status line shows the TURN or relay path.
    private func relayOnly() async {
        UserDefaults.standard.set(false, forKey: DeveloperOptions.relayOnlyKey)
        shell.tab = .workspaces
        await pause(14)
        demoLog.info("demo: settings developer")
        shell.tab = .settings
        await pause(1.0)
        shell.settingsPath = [.transport]
        await pause(2.0)
        demoLog.info("demo: relay only on")
        UserDefaults.standard.set(true, forKey: DeveloperOptions.relayOnlyKey)
        await pause(3.0)
        shell.tab = .workspaces
        demoLog.info("demo: workspaces")
    }

    private func rubber() async {
        shell.sidebar.open()
        await pause(1.0)
        await drag(150, duration: 0.6, release: 0)
        await pause(1.2)
        shell.sidebar.close()
        await pause(1.0)
    }

    private func settings() async {
        shell.tab = .settings
        await pause(1.5)
        shell.settingsScrollTarget = "bottom"
        await pause(2.0)
        shell.settingsPath = [.devices]
        await pause(1.5)
        shell.settingsPath = []
        await pause(1.0)
        shell.settingsScrollTarget = "top"
        await pause(1.5)
    }

    /// Settings scrolled to `target` ("bottom" or a section id) and left
    /// there, for still captures.
    private func settingsScrolled(to target: String) async {
        shell.tab = .settings
        await pause(0.8)
        shell.settingsScrollTarget = target
    }

    private func states() async {
        shell.tab = .workspaces
        await pause(1.0)
        shell.store.teamDataState = .loading
        await pause(2.0)
        shell.store.teamDataState = .failed
        await pause(2.0)
        shell.store.teamDataState = .loaded
        await pause(1.0)
        shell.store.isOffline = true
        await pause(2.0)
        shell.store.isOffline = false
        await pause(0.8)
        if let index = shell.store.teams.firstIndex(where: { $0.id == shell.store.activeTeamID }) {
            let macs = shell.store.teams[index].macs
            shell.store.teams[index].macs = macs.map { mac in
                var offline = mac
                offline.isOnline = false
                return offline
            }
            await pause(2.0)
            shell.store.teams[index].macs = []
            await pause(2.0)
            shell.store.teams[index].macs = macs
        }
        await pause(1.0)
        shell.toast = CmuxMobileToast(symbol: "checkmark", text: "Paired with cmux mini 2")
        await pause(2.0)
    }

    /// Open a workspace on its last tab, chat, switch tabs through the grid
    /// (zoom out, zoom into a card), leave, and reopen on the new last tab.
    private func workspaces() async {
        let store = shell.store
        let tabs = WorkspaceDemoDirector.shared
        store.requestOpen(tabID: "t-claude", in: "ws-cmux")
        shell.tab = .workspaces
        await pause(1.6)
        guard let ws = store.workspace(id: "ws-cmux") else { return }
        shell.workspacesPath = [ws]
        await pause(2.4)
        DemoDirector.shared.post(.chatSend("Summarize what changed in the transport layer"))
        await pause(7.0)
        tabs.post(.showGrid(true))
        await pause(2.2)
        tabs.post(.activate("t-zsh"))
        await pause(2.2)
        tabs.post(.showGrid(true))
        await pause(2.0)
        tabs.post(.activate("t-docs"))
        await pause(3.5)
        tabs.post(.showGrid(true))
        await pause(1.8)
        tabs.post(.showGrid(false))
        await pause(1.8)
        tabs.post(.exit)
        await pause(1.8)
        // Reopen: back on the browser tab left on screen (Leo 2026-11-14).
        shell.workspacesPath = [ws]
        await pause(2.6)
        tabs.post(.exit)
        await pause(1.5)
    }

    /// New workspace: tap (instant create and push), hold (the menu of other
    /// starts), pick one, then a refusal (the pushed screen pops, a toast).
    /// Taps and holds go to the real toolbar control: `sendActions` for the
    /// tap, the context menu interaction for the hold.
    private func workspaceNew() async {
        shell.tab = .workspaces
        await pause(1.8)
        step("tap")
        await tapNewWorkspace()
        await pause(1.2)
        step("pushed \(shell.workspacesPath.last?.title ?? "-")")
        await pause(2.4)
        WorkspaceDemoDirector.shared.post(.exit)
        await pause(1.6)
        step("open")
        WorkspaceComposeDemo.post(.open)
        await pause(3.2)
        WorkspaceComposeDemo.post(.close)
        await pause(0.5)
        step("pick claude")
        if let ws = shell.creator.create(start: .agent("claude")) { shell.workspacesPath.append(ws) }
        await pause(3.2)
        WorkspaceDemoDirector.shared.post(.exit)
        await pause(1.4)
        step("open again")
        WorkspaceComposeDemo.post(.open)
        await pause(2.4)
        WorkspaceComposeDemo.post(.close)
        await pause(0.5)
        step("refused")
        shell.mockCreation.failNext = "The Mac refused"
        await tapNewWorkspace()
        await pause(3.5)
    }

    /// No Mac: the Connect your Mac state, then the Mac appears (presence).
    private func connectMac() async {
        shell.tab = .workspaces
        guard let index = shell.store.teams.firstIndex(where: { $0.id == shell.store.activeTeamID }) else { return }
        let macs = shell.store.teams[index].macs
        shell.store.teams[index].macs = []
        await pause(5.0)
        step("mac appears")
        shell.store.teams[index].macs = macs
        await pause(2.5)
    }

    /// The active team has no Mac, another team has one: the empty state
    /// names the team shown and offers the other; the switch runs the
    /// button's own action.
    private func connectMacElsewhere() async {
        shell.tab = .workspaces
        guard let index = shell.store.teams.firstIndex(where: { $0.id == shell.store.activeTeamID }) else { return }
        shell.store.teams[index].macs = []
        await pause(3.5)
        guard let offer = shell.store.teamWithMacsElsewhere() else { return }
        step("switch to \(offer.team.name)")
        shell.switchTeam(to: offer.team.id)
        await pause(3.0)
    }

    /// The toolbar's New Workspace bar button view: the visible navigation
    /// bar's trailing item that has both a primary action and a menu.
    /// The compose button's plain start: its panel opens, then New Workspace in it, as a person taps.
    private func tapNewWorkspace() async {
        let before = shell.workspacesPath.count
        WorkspaceComposeDemo.post(.open)
        await pause(0.6)
        WorkspaceComposeDemo.post(.primary)
        await pause(0.2)
        if shell.workspacesPath.count == before, let ws = shell.creator.create() {
            step("tap fallback")
            shell.workspacesPath.append(ws)
        }
    }

    /// Waits (polling each 0.25 s) for `condition`, up to `timeout` seconds.
    @discardableResult
    private func until(_ timeout: Double, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return false }
            await pause(0.25)
        }
        return true
    }

    /// Phone approvals end to end (verify/phone-approvals.md): waits for the link and
    /// the Mac's pairing, then works through the plan in the `cmuxMobile.demo.approve` default
    /// (comma separated; default `allow,allow,allow`). Each `allow` or `deny` answers the
    /// next ask that reaches the Feed through the card's own path: Allow (signed
    /// with the approval key) or the reject option for a permission, the first option (signed) or Decline
    /// for a question. `signout` signs out as Settings does (the phone asks the Mac to
    /// forget it).
    private func approve() async {
        step("start")
        shell.showFeedForDemo()
        guard await until(120, { shell.live?.link.phase.isConnected == true }) else { return step("no link") }
        guard await until(180, { shell.live?.pairingState == .paired }) else {
            return step("not paired: \(String(describing: shell.live?.pairingState))")
        }
        step("paired")
        let feed = FeedStore.shared
        var answered: Set<String> = []
        let open = { feed.items.first { $0.needsYou && !answered.contains($0.id) } }
        let plan = (UserDefaults.standard.string(forKey: "cmuxMobile.demo.approve") ?? "allow,allow,allow")
            .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        for action in plan {
            if action == "signout" {
                step("sign out")
                await shell.auth.signOut()
                step("signed out")
                continue
            }
            guard await until(600, { open() != nil }), let item = open() else { return step("no more asks") }
            answered.insert(item.id)
            await pause(1.5)
            let allow = action != "deny"
            switch item.kind {
            case .permission(let request):
                let option = allow
                    ? request.options.first(where: { $0.kind == .allowOnce }) ?? request.options.first(where: \.isAllow)
                    : request.options.first(where: { $0.kind == .rejectOnce }) ?? request.options.first(where: { !$0.isAllow })
                guard let option else { continue }
                step("feed \(allow ? "allow" : "deny") \(item.id)")
                feed.respond(item.id, option: option)
            case .question(let question):
                if !allow {
                    step("feed decline \(item.id)")
                    feed.decline(item.id)
                    break
                }
                guard let first = question.items.first, let option = first.options.first else { continue }
                step("feed answer \(item.id)")
                feed.answer(item.id, answer: AgentQuestionAnswer(selections: [first.id: .init(optionIDs: [option.id])]))
            default:
                continue
            }
            await until(90) { feed.items.first { $0.id == item.id }.map { !$0.needsYou || $0.error != nil } ?? true }
            let after = feed.items.first { $0.id == item.id }
            step("result \(item.id): resolution=\(after?.resolution ?? "-") error=\(after?.error ?? "-")")
        }
        step("plan done")
    }

    /// The App Review demo's website terminal (`CMUX_MOBILE_REVIEW_DEMO=1`), sent each command of
    /// `CMUX_MOBILE_DEMO_TERMINAL_COMMANDS` (separated by `;;`) through its composer's own send,
    /// `CMUX_MOBILE_DEMO_TERMINAL_PAUSE` seconds apart (default 3): recordings of the demo shell's
    /// answers on a simulator that takes no taps.
    private func reviewTerminal() async {
        let env = ProcessInfo.processInfo.environment
        let commands = (env["CMUX_MOBILE_DEMO_TERMINAL_COMMANDS"] ?? "pwd")
            .components(separatedBy: ";;")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let pace = env["CMUX_MOBILE_DEMO_TERMINAL_PAUSE"].flatMap(Double.init) ?? 3
        let tabID = "review-t-web-zsh"
        step("review-terminal start")
        shell.tab = .workspaces
        guard await until(30, { shell.store.workspace(id: "review-ws-web") != nil }),
              let ws = shell.store.workspace(id: "review-ws-web") else { return step("review-terminal no workspace") }
        shell.store.requestOpen(tabID: tabID, in: ws.id)
        shell.workspacesPath = [ws]
        await pause(1.5)
        WorkspaceDemoDirector.shared.post(.activate(tabID))
        guard await until(20, { shell.terminalTabs.model(forTabID: tabID) != nil }),
              let model = shell.terminalTabs.model(forTabID: tabID) else { return step("review-terminal no model") }
        await pause(pace)
        for command in commands {
            model.composerText = command
            model.send()
            step("review-terminal sent \(command)")
            await pause(pace)
        }
        step("review-terminal done")
    }

    /// Live end to end (real Mac): the paired Mac's first terminal, with its colors printed in it,
    /// so a capture shows the terminal in that Mac's terminal theme (`cmux_next_pair_e2e.py --theme`).
    private func liveTerminal() async {
        step("live-terminal start")
        shell.tab = .workspaces
        guard await until(120, { shell.live?.link.phase.isConnected == true }) else { return step("live-terminal no link") }
        guard await until(60, { shell.store.workspaces.contains { $0.tabStubs.contains { $0.kind == .terminal } } }),
              let ws = shell.store.workspaces.first(where: { $0.tabStubs.contains { $0.kind == .terminal } }),
              let tab = ws.tabs.first(where: { $0.kind == .terminal }) else { return step("live-terminal no terminal") }
        shell.store.requestOpen(tabID: tab.id, in: ws.id)
        shell.workspacesPath = [ws]
        await pause(2)
        // A workspace opens on its layout's top-left pane: show the terminal tab itself.
        WorkspaceDemoDirector.shared.post(.activate(tab.id))
        guard await until(30, { shell.terminalTabs.model(forTabID: tab.id) != nil }),
              let model = shell.terminalTabs.model(forTabID: tab.id) else { return step("live-terminal no model") }
        await until(30) { model.connectionState.isAttached }
        await until(20) { model.debugState != "-" && !model.debugState.contains("draws=0 ") }
        await pause(1.5)
        // pair-e2e's terminal leg (`-cmux-mobile-terminal-e2e`) relaunches the phone to read what the Mac
        // printed while it was gone: the colour rows' `clear` erased exactly that (run 20261211T164942Z-30540),
        // so that leg gets the rows without it. (Without the rows at all, the leg's first typed line never
        // reached the Mac: run 20261211T174357Z-28078.)
        let clear = ProcessInfo.processInfo.arguments.contains("-cmux-mobile-terminal-e2e") ? "" : "clear; "
        model.composerText = clear + #"for i in 0 1 2 3 4 5 6 7; do printf "\e[4${i}m   "; done; printf "\e[0m\n"; "#
            + #"for i in 0 1 2 3 4 5 6 7; do printf "\e[10${i}m   "; done; printf "\e[0m\n"; "#
            + #"printf "\e[31mred \e[32mgreen \e[33myellow \e[34mblue \e[35mmagenta \e[36mcyan \e[1;37mbold\e[0m \e[2mfaint\e[0m\n""#
        model.send()
        await pause(2.5)
        let known = CmuxMobileTerminalThemes.shared.theme(for: ws.macID)?.background ?? "none"
        step("live-terminal theme \(model.hostTheme?.background ?? "none"), known for its Mac \(known), state \(model.debugState)")
        step("live-terminal shown")
    }

    /// Live end to end (real Mac): the paired Mac's first terminal timed at every hop
    /// (``TerminalLatencyBench``; needs `-CmuxMobileLatencyTrace`), its result in
    /// `Documents/termbench/result.json` for pair-e2e's `Pair-E2E-Terminal-Bench` leg.
    private func terminalBench() async {
        step("terminal-bench start")
        guard TerminalLatencyTrace.isEnabled else { return step("terminal-bench needs -CmuxMobileLatencyTrace") }
        shell.tab = .workspaces
        guard await until(120, { shell.live?.link.phase.isConnected == true }), let link = shell.live?.link else {
            return step("terminal-bench no link")
        }
        guard await until(60, { shell.store.workspaces.contains { $0.tabStubs.contains { $0.kind == .terminal } } }),
              let ws = shell.store.workspaces.first(where: { $0.tabStubs.contains { $0.kind == .terminal } }),
              let tab = ws.tabs.first(where: { $0.kind == .terminal }) else { return step("terminal-bench no terminal") }
        let openedAt = TerminalLatencyTrace.now()
        shell.store.requestOpen(tabID: tab.id, in: ws.id)
        shell.workspacesPath = [ws]
        WorkspaceDemoDirector.shared.post(.activate(tab.id))
        // The tab's model can come before its daemon session (a run lost to that, 2026-12-04): wait for both.
        var model: TerminalModel?
        var session: DaemonTerminalSession?
        for _ in 0..<6000 where session == nil {
            model = shell.terminalTabs.model(forTabID: tab.id)
            session = model?.session as? DaemonTerminalSession
            if session == nil { try? await Task.sleep(for: .milliseconds(5)) }
        }
        guard let model, let session else { return step("terminal-bench no live session") }
        var attachedAt: Double?
        for _ in 0..<6000 {
            if model.connectionState.isAttached { attachedAt = TerminalLatencyTrace.now(); break }
            try? await Task.sleep(for: .milliseconds(5))
        }
        step("terminal-bench attached in \(attachedAt.map { String(format: "%.0f ms", ($0 - openedAt) * 1000) } ?? "never")")
        await until(20) { model.debugState != "-" && !model.debugState.contains("draws=0 ") }
        await pause(1.5)
        var bench = TerminalLatencyBench(model: model, session: session, link: link) { step($0) }
        let url = await bench.run(openedAt: openedAt, attachedAt: attachedAt)
        step("terminal-bench done \(url?.path ?? "no result")")
    }

    /// Live end to end (real Mac): Mac online and connected, the daemon's
    /// workspaces, an agent tab streaming acpmux, Feed answers sent back,
    /// then a WebRTC ↔ WireGuard switch.
    private func live() async {
        step("start")
        shell.tab = .workspaces
        guard await until(60, { shell.live?.link.phase.isConnected == true }) else { return }
        guard await until(30, { !shell.store.workspaces.isEmpty }) else { return }
        await pause(2.5)
        // The sidebar: the personal space as "Personal" with its live Mac dots.
        step("sidebar")
        shell.sidebar.open()
        await pause(3)
        shell.sidebar.close()
        await pause(1.5)
        // Open the workspace that has an agent tab, on that tab.
        guard let ws = shell.store.workspaces.first(where: { $0.tabStubs.contains { $0.kind == .agent } }),
              let agent = ws.tabs.first(where: { $0.kind == .agent }) else { return }
        shell.store.requestOpen(tabID: agent.id, in: ws.id)
        step("open workspace \(ws.title) on \(agent.title)")
        shell.workspacesPath = [ws]
        await pause(4)
        let mac = shell.store.activeTeam?.macs.first { $0.id == ws.macID }?.name ?? "Mac"
        let chat = AgentSessionDirectory.shared.store(workspace: ws, tab: agent, macName: mac)
        chat.send(prompt: "What does the README say?")
        await pause(5)
        step("prompt ask")
        chat.send(prompt: "ask: rm -rf build")
        await until(15) { chat.pendingPermission != nil }
        await pause(2.5)
        // Answer from the Feed: Allow (refused for a phone), then Deny (reaches the Mac).
        shell.workspacesPath = []
        await pause(1)
        step("feed")
        shell.showFeedForDemo()
        await pause(3)
        let feed = FeedStore.shared
        await until(10) { feed.items.contains { if case .permission = $0.kind { return $0.needsYou }; return false } }
        if let item = feed.items.first(where: { if case .permission = $0.kind { return $0.needsYou }; return false }),
           case .permission(let request) = item.kind {
            step("feed allow \(item.id)")
            if let allow = request.options.first(where: \.isAllow) { feed.respond(item.id, option: allow) }
            await pause(3.5)
            step("feed deny \(item.id)")
            if let deny = request.options.first(where: { !$0.isAllow }) { feed.respond(item.id, option: deny) }
            await pause(3)
        }
        // A question: answered from the Feed.
        step("prompt question")
        chat.send(prompt: "question: Which approach?")
        await until(15) { feed.items.contains { if case .question = $0.kind { return $0.needsYou }; return false } }
        await pause(2.5)
        if let item = feed.items.first(where: { if case .question = $0.kind { return $0.needsYou }; return false }),
           case .question(let question) = item.kind, let first = question.items.first, let option = first.options.first {
            step("feed answer \(item.id)")
            feed.answer(item.id, answer: AgentQuestionAnswer(selections: [first.id: .init(optionIDs: [option.id])]))
            await pause(3.5)
        }
        // Transport switch: WebRTC (no TURN: fails gracefully), then back to WireGuard.
        shell.tab = .workspaces
        await pause(2)
        step("transport webrtc")
        shell.settings.transport = .webrtc
        await until(45) { if case .waiting = shell.live?.link.phase { return true }; return false }
        await pause(4)
        step("transport wireguard")
        shell.settings.transport = .wireguard
        await until(30) { shell.live?.link.phase.isConnected == true }
        await pause(4)
    }

    private func step(_ name: String) {
        demoLog.info("demo step: \(name, privacy: .public)")
    }

    /// A workspace first opens on its layout's top-left pane's active tab (user 2026-11-11), and
    /// opened again in the same launch on the tab left on screen (Leo 2026-11-14): ws-cmux laid
    /// out as zsh | (Claude, docs) with the right pane focused on the Mac. Open (zsh), switch to
    /// docs, leave, open again (docs).
    private func workspaceOpenTopLeft() async {
        let store = shell.store
        let tabs = WorkspaceDemoDirector.shared
        guard var ws = store.workspace(id: "ws-cmux") else { return }
        ws.activeTabID = "t-claude"
        ws.layout = WorkspaceLayout(screens: [WorkspaceLayout.Screen(id: 1, isActive: true, panes: [
            WorkspaceLayout.Pane(id: 2, tabIDs: ["t-claude", "t-docs"], activeTabID: "t-claude", isFocused: true),
            WorkspaceLayout.Pane(id: 1, tabIDs: ["t-zsh"], activeTabID: "t-zsh"),
        ], root: .split(id: 9, axis: .horizontal, ratio: 0.5, first: .pane(1), second: .pane(2)))])
        store.workspaces = store.workspaces.map { $0.id == ws.id ? ws : $0 }
        shell.tab = .workspaces
        await pause(1.6)
        step("open")
        shell.workspacesPath = [ws]
        await pause(6.0)
        step("switch to docs")
        tabs.post(.activate("t-docs"))
        await pause(4.0)
        tabs.post(.exit)
        await pause(3.0)
        step("reopen")
        shell.workspacesPath = [ws]
        await pause(6.0)
    }

    /// After a relaunch: the workspace opens on the tab used last before it.
    private func workspacesReopen() async {
        shell.tab = .workspaces
        await pause(1.6)
        guard let ws = shell.store.workspace(id: "ws-cmux") else { return }
        shell.workspacesPath = [ws]
        await pause(3.0)
        WorkspaceDemoDirector.shared.post(.showGrid(true))
        await pause(2.2)
        WorkspaceDemoDirector.shared.post(.showGrid(false))
        await pause(2.0)
    }

    /// The Chief tab (its root is the conversation), send (receipt, typing, reply), send
    /// again, scroll. The iPhone offers no tapbacks (`ConversationFeatures.iOSTapbacks`).
    private func chief() async {
        let hook = ChiefDemoHook.shared
        shell.tab = .chief
        await pause(2.4)
        hook.lab("send thanks! what's the status?")
        await pause(8.7)
        hook.lab("send yes, allow it")
        await pause(6.5)
        hook.scroll(toTop: true)
        await pause(2.2)
        hook.scroll(toTop: false)
        await pause(2.5)
    }

    /// Chief parity (verify/chief-parity.md): Home without a title; New
    /// Message to an agent (opens its chat), then to Chief (opens the Chief
    /// conversation over the already-connected shared store, which used to
    /// leave the header empty); the send-time drawer through its own pan
    /// steps, held, then released; a photo send; the Photos drawer; back.
    /// Chief's settings in place of contact details (verify/chief-mac-parity.md):
    /// opens Chief, its settings from the header, and flips Hide Alerts and
    /// Send Read Receipts on and off the way a tap changes them.
    private func chiefSettings() async {
        let hook = ChiefDemoHook.shared
        let session = ChiefSession.shared
        shell.tab = .chief
        await pause(2.0)
        mark("header taken over: \(hook.headerTakenOver)")
        hook.openSettings()
        await pause(1.5)
        for (label, change) in [("hide alerts on", { session.setMuted(true) }), ("hide alerts off", { session.setMuted(false) }),
                                ("receipts off", { session.setSendsReadReceipts(false) }), ("receipts on", { session.setSendsReadReceipts(true) })] {
            mark(label)
            withAnimation(.default.unlessReduceMotion) { change() }
            await pause(1.5)
        }
        mark("end")
    }

    /// A call is to the Chief called (Aziz 2026-11-05): a Cloud Chief "Atlas" is the default
    /// Chief, and the Mac Chief's info page is open; its Call must reach the Mac Chief, not Atlas.
    /// The UI test taps Call (CMUX_MOBILE_CALL_DEMO=1: the scripted call link).
    private func callScope() async {
        ChiefSources.shared.showDemoCloudChief(named: "Atlas")
        shell.tab = .chief
        await pause(1.5)
        shell.openInChief(.chief(.mac))
        await pause(2.0)
        ChiefDemoHook.shared.openSettings()
        mark("mac chief info")
    }

    private func chiefParity() async {
        let hook = ChiefDemoHook.shared
        shell.tab = .chief
        mark("home")
        await pause(2.5)
        // Message Chief: the root conversation with the keyboard up (SPEC 1.4).
        mark("compose chief")
        shell.openInChief(.chiefComposing(ChiefSources.shared.primaryPlace))
        await pause(2.0)
        mark("compose chief send")
        hook.lab("send what's the status?")
        await pause(7.0)
        // The send-time drawer is swiped with real touches (verify/imsg-parity.sh).
        mark("photo")
        hook.attachPhoto(Self.samplePhoto())
        await pause(6.5)
        mark("photos drawer")
        hook.photoLab("drawer")
        await pause(3.0)
        hook.photoLab("close")
        await pause(2.0)
        mark("back")
        if !shell.chiefPath.isEmpty { shell.chiefPath.removeLast() }
        await pause(2.5)
        mark("end")
    }

    /// Chief videos with no touches and no Photos access (the What's New clip,
    /// release-notes/next/clips/2026-12-06-iphone-chief-videos.json): a sample video attached as
    /// Files hands one over, its card prepared, sent, answered by the demo Chief and played.
    private func chiefVideosTour() async {
        let hook = ChiefDemoHook.shared
        shell.tab = .chief
        let sample = DemoVideoSeed.samples[0]
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(sample.name)
        try? FileManager.default.removeItem(at: url)
        do {
            try await Task.detached(priority: .userInitiated) { try await DemoVideoSeed.write(sample, to: url) }.value
        } catch {
            mark("video tour: no sample (\(error))")
            return
        }
        await pause(1.5)
        mark("video attach \(hook.photoLab("video \(url.path)"))")
        // Send once the card is ready (Send is held while it prepares).
        for _ in 0..<40 {
            await pause(0.5)
            if hook.photoLab("send") == "ok" { break }
        }
        mark("video sent")
        await pause(5.0)
        mark("video play \(hook.photoLab("play"))")
        await pause(4.0)
        hook.photoLab("close")
        mark("end")
    }

    /// A 1200 x 900 test photo (a gradient and a grid), rendered on device.
    private static func samplePhoto() -> UIImage {
        let size = CGSize(width: 1200, height: 900)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            let colors = [UIColor.systemTeal.cgColor, UIColor.systemIndigo.cgColor] as CFArray
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) {
                context.cgContext.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: size.width, y: size.height), options: [])
            }
            UIColor.white.withAlphaComponent(0.35).setStroke()
            for x in stride(from: 0, through: size.width, by: 100) {
                context.cgContext.move(to: CGPoint(x: x, y: 0)); context.cgContext.addLine(to: CGPoint(x: x, y: size.height))
            }
            for y in stride(from: 0, through: size.height, by: 100) {
                context.cgContext.move(to: CGPoint(x: 0, y: y)); context.cgContext.addLine(to: CGPoint(x: size.width, y: y))
            }
            context.cgContext.strokePath()
        }
    }

    /// Appends a wall-clock mark to `Documents/terminal-demo-timeline.txt`
    /// (the terminal verification scripts line these up with the recording).
    private func mark(_ label: String) {
        if label != "state", let model = shell.terminalTabs.model(forTabID: "t-zsh") { mark("state", model.debugState) }
        mark(label, nil)
    }

    private func mark(_ label: String, _ detail: String?) {
        let label = detail.map { "\(label) \($0)" } ?? label
        let line = String(format: "%.3f %@\n", Date().timeIntervalSince1970, label)
        guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let url = documents.appendingPathComponent("terminal-demo-timeline.txt")
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
            try? handle.close()
        } else {
            try? Data(line.utf8).write(to: url)
        }
    }

    /// The terminal tab inside a workspace (embedded chrome): composer and
    /// key bar riding the keyboard above TabsKit's toolbar, TUI mode pinned
    /// to the composer, the grid card snapshot, a tab switch away and back
    /// (scrollback kept), Files and Links from the page menu, and leaving.
    private func workspaceTerminal() async {
        let store = shell.store
        let tabs = WorkspaceDemoDirector.shared
        store.requestOpen(tabID: "t-zsh", in: "ws-cmux")
        shell.tab = .workspaces
        await pause(1.2)
        guard let ws = store.workspace(id: "ws-cmux") else { return }
        mark("open workspace")
        shell.workspacesPath = [ws]
        await pause(3.0)
        guard let model = shell.terminalTabs.model(forTabID: "t-zsh") else { return }
        mark("keyboard show (composer)")
        model.toggleKeyboard()
        await pause(1.8)
        mark("type")
        for character in "ls -la" {
            model.composerText.append(character)
            await pause(0.07)
        }
        await pause(0.5)
        mark("send")
        model.send()
        await pause(1.2)
        mark("keyboard hide")
        model.toggleKeyboard()
        await pause(1.8)
        mark("keyboard show")
        model.toggleKeyboard()
        await pause(1.8)
        mark("keyboard hide")
        model.toggleKeyboard()
        await pause(1.5)
        mark("run htop")
        model.composerText = "htop"
        model.send()
        await pause(2.5)
        mark("keyboard show (direct)")
        model.toggleKeyboard()
        await pause(2.2)
        mark("keyboard hide")
        model.toggleKeyboard()
        await pause(2.2)
        mark("keyboard show")
        model.toggleKeyboard()
        await pause(2.0)
        mark("keyboard hide")
        model.toggleKeyboard()
        await pause(1.8)
        mark("quit htop")
        model.composerText = "q"
        model.sendWithoutReturn()
        await pause(1.8)
        mark("grid")
        tabs.post(.showGrid(true))
        await pause(2.4)
        mark("agent tab")
        tabs.post(.activate("t-claude"))
        await pause(2.4)
        mark("grid")
        tabs.post(.showGrid(true))
        await pause(2.0)
        mark("terminal tab again")
        tabs.post(.activate("t-zsh"))
        await pause(2.4)
        mark("files and links")
        model.showFilesAndLinks()
        await pause(2.6)
        model.showArtifacts = false
        await pause(1.6)
        mark("exit")
        tabs.post(.exit)
        await pause(1.8)
        mark("end")
    }

    /// V5-6: a terminal page longer than its card, then the grid with that
    /// tab active: the card must show the newest rows (#0000400) and the
    /// prompt at its bottom edge, not the page's top.
    private func workspaceTerminalCard() async {
        let store = shell.store
        let tabs = WorkspaceDemoDirector.shared
        store.requestOpen(tabID: "t-zsh", in: "ws-cmux")
        shell.tab = .workspaces
        await pause(1.2)
        guard let ws = store.workspace(id: "ws-cmux") else { return }
        shell.workspacesPath = [ws]
        await pause(3.0)
        guard let model = shell.terminalTabs.model(forTabID: "t-zsh") else { return }
        model.composerText = "stream 400 2"
        model.send()
        await pause(3.0)
        mark("grid")
        tabs.post(.showGrid(true))
        await pause(8.0)
        mark("end")
    }

    // MARK: Full-app walkthrough (polish pass), in three recordings

    /// Home, Chief, back; Workspaces, a workspace on its last tab (agent),
    /// the grid, the terminal tab with the keyboard, the agent tab, leave.
    private func tourHomeAndWorkspaces() async {
        let store = shell.store
        let tabs = WorkspaceDemoDirector.shared
        store.requestOpen(tabID: "t-claude", in: "ws-cmux")
        mark("home")
        shell.tab = .chief
        await pause(2.4)
        mark("chief")
        await pause(2.4)
        mark("chief send")
        _ = ChiefDemoHook.shared.lab("send thanks! what's the status?")
        await pause(6.0)
        mark("home back")
        if !shell.chiefPath.isEmpty { shell.chiefPath.removeLast() }
        await pause(2.0)
        mark("workspaces")
        shell.tab = .workspaces
        await pause(2.0)
        guard let ws = store.workspace(id: "ws-cmux") else { return }
        mark("workspace (last tab: agent)")
        shell.workspacesPath = [ws]
        await pause(2.8)
        mark("grid")
        tabs.post(.showGrid(true))
        await pause(2.2)
        mark("terminal tab")
        tabs.post(.activate("t-zsh"))
        await pause(2.6)
        if let model = shell.terminalTabs.model(forTabID: "t-zsh") {
            mark("keyboard show")
            model.toggleKeyboard()
            await pause(1.6)
            for character in "git status" {
                model.composerText.append(character)
                await pause(0.07)
            }
            await pause(0.4)
            mark("send")
            model.send()
            await pause(1.4)
            mark("keyboard hide")
            model.toggleKeyboard()
            await pause(1.6)
        }
        mark("grid")
        tabs.post(.showGrid(true))
        await pause(2.0)
        mark("agent tab")
        tabs.post(.activate("t-claude"))
        await pause(2.4)
        mark("exit")
        tabs.post(.exit)
        await pause(2.0)
        mark("end")
    }

    /// Feed: scroll, Show more, answer a question inline, open an event in
    /// its agent chat, a streamed turn (permission and question answered),
    /// the diff viewer (file, Split and back), the Changes list.
    private func tourFeedChatDiff() async {
        let director = DemoDirector.shared
        func post(_ command: DemoDirector.Command, _ label: String, then seconds: Double) async {
            mark(label)
            director.post(command)
            await pause(seconds)
        }
        mark("feed")
        shell.showFeedForDemo()
        await pause(2.4)
        await post(.feedScroll(toEvent: "f-long"), "scroll", then: 1.6)
        await post(.feedExpand(event: "f-long"), "show more", then: 2.2)
        await post(.feedScrollTop, "top", then: 1.6)
        await post(.answerQuestion(id: "feed-q-release", picks: [["rc"], ["transport", "feed", "diff"], ["yes"]]), "answer inline", then: 5.0)
        await post(.feedOpen(event: "f-finished"), "open event", then: 2.2)
        guard let chat = AgentSessionDirectory.shared.existingStore(id: "t-claude") else { return }
        if chat.pendingQuestion?.id == "q-waiting" {
            await post(.answerQuestion(id: "q-waiting", picks: [["webrtc"], ["connection"]]), "answer waiting", then: 0.5)
        }
        await waitFor(seconds: 30) { !chat.isRunning }
        await post(.chatSend("Make the transport layer switchable between WebRTC and WireGuard, and add tests"), "chat send", then: 3.0)
        await waitFor(seconds: 30) { chat.pendingPermission != nil }
        await pause(1.4)
        await post(.chatPermission(optionKind: "allow_once"), "allow once", then: 0.5)
        await waitFor(seconds: 30) { chat.pendingQuestion != nil }
        await pause(1.2)
        await post(.answerQuestion(id: "q-transport", picks: [["wireguard"], ["connection", "per-mac"]]), "answer question", then: 0.5)
        await waitFor(seconds: 40) { !chat.isRunning }
        await pause(1.6)
        await post(.chatOpenFirstFile, "diff file", then: 2.2)
        await post(.diffExpandFirst, "expand context", then: 1.4)
        await post(.diffSetSplit(true), "split", then: 2.2)
        await post(.diffSetSplit(false), "unified", then: 1.2)
        await post(.navigateBack, "back to chat", then: 1.4)
        await post(.chatOpenChanges, "changes list", then: 2.6)
        await post(.navigateBack, "back to chat", then: 1.6)
        mark("end")
    }

    /// Settings (transport switch), the sidebar (team switch), the team
    /// appearance editor (color and emoji).
    private func tourSettingsAndSidebar() async {
        mark("settings")
        shell.tab = .settings
        await pause(2.2)
        let original = shell.settings.transport
        mark("transport switch")
        shell.settings.transport = original == .webrtc ? .wireguard : .webrtc
        await pause(1.8)
        shell.settings.transport = original
        await pause(1.4)
        mark("sidebar")
        shell.sidebar.open()
        await pause(1.8)
        mark("team switch")
        if let next = shell.store.teams.first(where: { $0.id != shell.store.activeTeamID }) {
            shell.switchTeam(to: next.id)
        }
        await pause(2.0)
        mark("sidebar again")
        shell.sidebar.open()
        await pause(1.6)
        mark("editor")
        shell.editingTeam = shell.store.activeTeam
        await pause(2.0)
        let director = DemoDirector.shared
        mark("color")
        director.post(.editorColor(hex: CmuxMobileTheme.standard.colors.teamPalette.dropFirst(4).first?.dark ?? "#30D158"))
        await pause(1.4)
        mark("emoji")
        director.post(.editorEmoji("🚀"))
        await pause(1.4)
        mark("done")
        director.post(.editorDone)
        await pause(1.8)
        mark("close sidebar")
        shell.sidebar.close()
        await pause(1.6)
        mark("end")
    }

    /// Re-checks `condition` when observed state changes, up to a deadline.
    private func waitFor(seconds: Double, _ condition: @escaping @MainActor () -> Bool) async {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                withObservationTracking { _ = condition() } onChange: { continuation.resume() }
            }
        }
    }

    /// `-cmux-mobile-team-transparent` (layout captures): the first two
    /// teams that are not the personal space show an emoji and a letter with
    /// no background.
    func seedTransparentTeams() {
        let teams = shell.store.teams.filter { !$0.isPersonalSpace }
        for (team, glyph) in zip(teams, ["🚀", "Q"]) {
            var appearance = team.appearance
            appearance.glyph = .custom(glyph)
            appearance.isTransparent = true
            shell.store.setAppearance(appearance, for: team.id)
        }
    }

    private func editor() async {
        shell.sidebar.open()
        await pause(1.2)
        shell.editingTeam = shell.store.activeTeam
        await pause(3.0)
    }
}

/// Counts the keyboard's will-change notifications (the toggle demo times its second press from one).
@MainActor
private final class KeyboardWillCounter: NSObject {
    private(set) var count = 0
    private var pending: (delay: Double, action: @MainActor @Sendable () -> Void)?

    override init() {
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(will), name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
    }

    /// Runs `action` once, `delay` seconds after the next will-change is posted.
    func after(next delay: Double, _ action: @escaping @MainActor @Sendable () -> Void) {
        pending = (delay, action)
    }

    func cancel() { pending = nil }

    @objc private func will() {
        count += 1
        guard let next = pending else { return }
        pending = nil
        let action = next.action
        DispatchQueue.main.asyncAfter(deadline: .now() + next.delay) {
            // main-proof: the main queue runs it
            MainActor.assumeIsolated { action() }
        }
    }

    func stop() { NotificationCenter.default.removeObserver(self) }
}

/// Awaits display frames.
@MainActor
private final class FrameClock: NSObject {
    private var link: CADisplayLink?
    private var waiter: CheckedContinuation<Double, Never>?

    func next() async -> Double {
        await withCheckedContinuation { continuation in
            waiter = continuation
            if link == nil {
                let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
                link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
                link.add(to: .main, forMode: .common)
                self.link = link
            }
        }
    }

    @objc private func tick(_ link: CADisplayLink) {
        guard let waiter else { return }
        self.waiter = nil
        waiter.resume(returning: link.targetTimestamp)
    }

    func stop() {
        link?.invalidate()
        link = nil
    }
}
/// The scripted Mac of `-cmux-mobile-demo start-on-send`: what its `agent-session-start` answers,
/// each after a pause (so "Starting Claude…" shows), and the demo agent the started chat runs on.
@MainActor
final class DemoStartScript {
    let script: String
    /// The started chat of each tab: once bound, the tab opens on it.
    private var bound: [String: DemoBoundSession] = [:]
    private var answers: [AppTabStartResult]
    private let pause: Duration
    /// The scripted Mac's catalog (`CMUX_MOBILE_DEMO_MAC_CATALOG`: its `_acpmux/harnesses` and
    /// `_acpmux/models` replies, `{harnesses, models}`), read as the live app reads them; nil: the
    /// tab's composer shows no picker before the first message, as before.
    private let catalog: AgentCatalog?
    /// How long the scripted Mac takes to answer the catalog (`CMUX_MOBILE_DEMO_CATALOG_DELAY`).
    private let catalogDelay: Duration
    /// What this phone kept of the Mac's last catalog, as the live app keeps it (in memory here).
    private let kept = AgentCatalogCache(directory: nil)
    /// What each tab's first message started its chat with (the picks before it).
    private(set) var starts: [String: AgentChatStart] = [:]

    /// A made-up Mac with two agents a phone can start, for the harness switch's clip.
    static let twoAgentCatalog = AgentCatalog(harnesses: [
        AgentHarnessChoice(id: "claude", name: "Claude Code", family: "claude", isDefault: true,
                           models: [AgentModelChoice(id: "opus-9", name: "Opus 9", efforts: ["low", "medium", "high"], defaultEffort: "high"),
                                    AgentModelChoice(id: "sonnet-9", name: "Sonnet 9", efforts: ["low", "medium", "high"], defaultEffort: "medium")],
                           defaultModel: "opus-9", startEffort: "high",
                           reportedModes: [AgentSettingChoice(id: "default", name: "Manual"), AgentSettingChoice(id: "plan", name: "Plan"),
                                           AgentSettingChoice(id: "bypassPermissions", name: "Bypass permissions")]),
        AgentHarnessChoice(id: "codex", name: "Codex", family: "codex",
                           models: [AgentModelChoice(id: "luna-2", name: "Luna 2", efforts: ["low", "medium", "high"], defaultEffort: "medium"),
                                    AgentModelChoice(id: "sol-2", name: "Sol 2", efforts: ["low", "medium", "high"], defaultEffort: "high")],
                           defaultModel: "sol-2", startEffort: "medium",
                           reportedModes: [AgentSettingChoice(id: "ask", name: "Ask"),
                                           AgentSettingChoice(id: "agent-full-access", name: "Agent (full access)")]),
    ])

    init(_ script: String, catalog shown: AgentCatalog? = nil) {
        self.script = script
        let environment = ProcessInfo.processInfo.environment
        let seconds = Double(environment["CMUX_MOBILE_START_PAUSE"] ?? "") ?? 2
        pause = .milliseconds(Int(seconds * 1000))
        catalog = shown ?? environment["CMUX_MOBILE_DEMO_MAC_CATALOG"].flatMap { text in
            guard let data = text.data(using: .utf8), let reply = try? JSONDecoder().decode(JSONValue.self, from: data),
                  let harnesses = reply["harnesses"] else { return nil }
            return AgentCatalog(harnesses: harnesses, models: reply["models"])
        }
        catalogDelay = .milliseconds(Int((Double(environment["CMUX_MOBILE_DEMO_CATALOG_DELAY"] ?? "") ?? 1.5) * 1000))
        switch script {
        case "offline": answers = [.offline, .offline, .offline, .bound(session: "demo-session")]
        case "stay-offline": answers = Array(repeating: .offline, count: 400)
        case "home": answers = [.homeUnconfirmed(cwd: "/Users/demo"), .bound(session: "demo-session")]
        default: answers = [.bound(session: "demo-session")]
        }
    }

    func source(for summary: AgentSessionSummary) -> any AgentSessionSource {
        var summary = summary
        summary.status = .idle
        if let session = bound[summary.id] { return session }
        let tab = summary.id
        let harness = summary.harness
        var hooks = StartOnSendAgentSource.Hooks(
            startWith: { [self] _, start in
                starts[tab] = start
                try await Task.sleep(for: pause)
                if script == "fail" {
                    throw WorkspaceCreationError("claude isn't installed on this Mac.", isForPerson: true)
                }
                if script == "above-home" {
                    throw WorkspaceCreationError(AgentStartCopy.aboveHome("/Users"), isForPerson: true)
                }
                return answers.isEmpty ? .bound(session: "demo-session") : answers.removeFirst()
            },
            sessionSource: { [self] _ in
                let session = DemoBoundSession(inner: startedAgent(summary, start: starts[tab]))
                bound[tab] = session
                // As the Mac's tree listing the binding does: the chat opens on its session.
                Task { @MainActor in AgentSessionDirectory.shared.invalidate(id: summary.id, macID: summary.macID) }
                return session
            },
            waitForMac: { [self] in
                try? await Task.sleep(for: pause)
                return true
            },
            choices: choices(harness: harness))
        // As the live app's: the composer's folder chip chooses the folder before the first message.
        hooks.choosesFolder = true
        let source = StartOnSendAgentSource(summary: summary, macName: "MacBook Pro", supported: script != "older", hooks: hooks)
        if script == "stay-offline" { source.macWaits = 400 }
        return source
    }

    /// As the live app reads a new chat's choices: the kept catalog at once, then the scripted
    /// Mac's answer after its delay, which is kept. nil without a catalog: no picker before the
    /// first message, as before.
    private func choices(harness: String) -> NewChatPicker.Read? {
        guard catalog != nil else { return nil }
        return { [self] in
            let shown: AgentNewChatChoices? = kept.entry(account: "demo", mac: "mac-studio")
                .flatMap { AgentNewChatChoices(catalog: $0.catalog, harness: harness) }
            let (answers, continuation) = AsyncStream<AgentNewChatChoices?>.makeStream()
            Task { @MainActor [self] in
                try? await Task.sleep(for: catalogDelay)
                if let catalog {
                    kept.save(catalog, account: "demo", mac: "mac-studio")
                    continuation.yield(AgentNewChatChoices(catalog: catalog, harness: harness))
                }
                continuation.finish()
            }
            return (kept: shown, answers: answers)
        }
    }

    /// The demo agent a start runs: with the Mac's catalog, on the model and effort the first
    /// message started it with (the Mac's start values for what was not picked), as acpmux's start
    /// and `session/set_config_option` before the first prompt leave the chat.
    private func startedAgent(_ summary: AgentSessionSummary, start: AgentChatStart?) -> MockAgentSession {
        guard let catalog, let choices = AgentNewChatChoices(catalog: catalog, harness: start?.harness ?? summary.harness) else {
            return MockAgentSession(summary: summary, richFirstTurn: true, history: false)
        }
        // Started on another harness than the tab's: the Mac binds the tab with the harness the
        // chat runs (`agent-session-start`), so its tree then lists that agent, and the rebuilt
        // chat's header and picker mark name it. The demo has no tree; its started chat does so.
        var summary = summary
        if choices.harness.id != summary.harness {
            summary.harness = choices.harness.id
            summary.agentName = choices.harness.name
        }
        let picks = start ?? AgentChatStart()
        let efforts = choices.efforts(picks)
        let effort = efforts.isEmpty ? nil : ACPConfigOption(
            id: choices.effortOptionID, name: "Effort", category: "thought_level", currentValue: choices.effort(picks),
            options: efforts.map { ACPConfigOption.Value(value: $0.id, name: $0.name) })
        return MockAgentSession(summary: summary, models: choices.models(picks).map { ACPModelInfo(id: $0.id, name: $0.displayName) },
                                model: choices.model(picks), effortOption: effort)
    }
}

/// The started demo chat: messages handed over before the chat reads it wait, then go to the
/// demo agent once it does (the live hub's session source takes them at once).
@MainActor
final class DemoBoundSession: AgentSessionSource {
    let inner: MockAgentSession
    private var held: [AgentClientIntent] = []
    private var reading = false
    var summary: AgentSessionSummary { inner.summary }

    init(inner: MockAgentSession) { self.inner = inner }

    func events() -> AsyncStream<AgentSessionEvent> {
        let stream = inner.events()
        reading = true
        let waiting = held
        held = []
        for intent in waiting { inner.send(intent) }
        return stream
    }

    func send(_ intent: AgentClientIntent) {
        if reading { inner.send(intent) } else { held.append(intent) }
    }
}

/// A demo chat whose history comes `delay` late, as from a slow Mac: it says it loads history
/// (``AgentSessionSource/loadsHistory``) and says when it caught up.
@MainActor
final class DelayedHistorySource: AgentSessionSource {
    let inner: MockAgentSession
    let delay: Duration

    init(inner: MockAgentSession, delay: Duration) {
        self.inner = inner
        self.delay = delay
    }

    var summary: AgentSessionSummary { inner.summary }
    var loadsHistory: Bool { true }

    func events() -> AsyncStream<AgentSessionEvent> {
        let (stream, continuation) = AsyncStream<AgentSessionEvent>.makeStream(bufferingPolicy: .unbounded)
        let inner = inner, delay = delay
        Task { @MainActor in
            // Demo only: stands in for a Mac that answers late.
            try? await Task.sleep(for: delay)
            var first = true
            for await event in inner.events() {
                continuation.yield(event)
                if first {
                    first = false
                    continuation.yield(.historyLoading(false))
                }
            }
            continuation.finish()
        }
        return stream
    }

    func send(_ intent: AgentClientIntent) { inner.send(intent) }
}

/// A demo Mac that records a message late (`instant-send`): the message is shown at once, as the
/// live source shows one (`AcpmuxSessionSource.show`: its turn under a "held-" id, in one batch),
/// and the demo agent's own record of it takes that turn's place in one batch after `delay`. With
/// `refuses`, the Mac refuses it instead: it leaves the transcript and comes back to the composer.
@MainActor
final class SlowEchoAgentSource: AgentSessionSource {
    let inner: MockAgentSession
    let delay: Duration
    /// What the demo Mac does with a message (`CMUX_MOBILE_ECHO`).
    enum Mode: String {
        case late, refuse, offline, timeout
    }
    let mode: Mode
    /// The first send failed already: the next one goes.
    private var failedOnce = false
    private var out: AsyncStream<AgentSessionEvent>.Continuation?
    /// Shown messages the demo Mac has not recorded yet: prompt id to the shown turn's id.
    private var shown: [String: String] = [:]
    private var running = false

    init(inner: MockAgentSession, delay: Duration, mode: Mode) {
        self.inner = inner
        self.delay = delay
        self.mode = mode
    }

    var summary: AgentSessionSummary { inner.summary }

    func events() -> AsyncStream<AgentSessionEvent> {
        let (stream, continuation) = AsyncStream<AgentSessionEvent>.makeStream(bufferingPolicy: .unbounded)
        out = continuation
        let inner = inner
        Task { @MainActor [weak self] in
            // The record of a shown message and its turn's start go out together with the event
            // that takes the shown turn away: one change, as the live source swaps them.
            var swap: [AgentSessionEvent] = []
            for await event in inner.events() {
                guard let self else { break }
                switch event {
                case .userMessage(_, let promptId, _, _, _) where self.shown[promptId] != nil:
                    let held = self.shown.removeValue(forKey: promptId) ?? ""
                    swap = [.startWithdrawn(turnId: held, promptIDs: [promptId]), event]
                    continue
                case .turnStarted where !swap.isEmpty:
                    continuation.yield(.batch(swap + [event]))
                    swap = []
                    self.running = true
                    continue
                case .turnStarted:
                    self.running = true
                case .turnResult:
                    self.running = false
                default:
                    break
                }
                continuation.yield(event)
            }
            continuation.finish()
        }
        return stream
    }

    func send(_ intent: AgentClientIntent) {
        guard case .prompt(let text, let attachments, _, let promptID, _) = intent, !running, shown.isEmpty else {
            inner.send(intent)
            return
        }
        let held = "held-\(promptID)"
        shown[promptID] = held
        let fails = (mode == .refuse || mode == .timeout) && !failedOnce
        let waits = mode == .offline || (mode == .timeout && fails)
        if fails { failedOnce = true }
        let reason = mode == .refuse ? "Claude is signed out on Mac. Not sent."
            : AgentChatStore.unreachableNotSentReason(macName: inner.summary.macName, seconds: 10)
        let now = Date()
        out?.yield(.batch([
            .userMessage(text: text, promptId: promptID, turnId: held, attachments: attachments, at: now),
            .turnStarted(turnId: held, at: now),
            .startState(turnId: held, label: waits ? AgentStartCopy.waiting(inner.summary.macName) : nil),
        ]))
        Task { @MainActor [weak self] in
            guard let self else { return }
            // Demo only: stands in for the link's round trip to a slow Mac.
            try? await Task.sleep(for: self.delay)
            if fails {
                self.shown[promptID] = nil
                self.out?.yield(.batch([
                    .startWithdrawn(turnId: held, promptIDs: [promptID]),
                    .promptNotSent(text: text, attachments: attachments, promptID: promptID, reason: reason),
                ]))
            } else {
                self.inner.send(intent)
            }
        }
    }
}
#endif
