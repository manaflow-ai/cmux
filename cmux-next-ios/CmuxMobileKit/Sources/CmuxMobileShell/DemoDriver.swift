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
    nonisolated static let names: Set<String> = Set(["tailscale-phone-off", "tailscale-mac-off", "tailscale-unreachable", "tailscale-no-answer", "tailscale-fallback", "tailscale-tour", "drawer", "settings", "settings-bottom", "settings-middle", "states", "retry-workspaces", "retry-first-launch", "retry-first-launch-offline", "retry-first-launch-failed", "retry-refresh-failed", "retry-offline", "retry-workspaces-updating", "retry-home-updating", "retry-chat-updating", "retry-feed", "retry-terminal", "retry-home-offline", "retry-home-failed", "retry-home-unreachable-empty", "retry-home-asleep-empty", "editor", "rubber", "workspaces", "workspaces-reopen", "chief", "chief-parity", "chief-open", "chief-settings", "home-showcase", "live", "workspace-new", "connect-mac", "connect-mac-no-account", "connect-mac-elsewhere", "relay-only", "approve", "disclosure-chat", "kbd-chat", "offline-send", "offline-held", "kbd-tab", "kbd-new", "kbd-feed", "kbd-empty", "kbd-chat-empty", "ws-terminal-idle", "ws-terminal-fit", "ws-terminal-reattach", "ws-terminal-offline-cover", "ws-terminal-composer", "ws-terminal-cancel-send", "ws-terminal-kbd-toggles", "ws-terminal-armed", "large-preview", "large-preview-low-space", "voice-chat", "voice-terminal", "workspace-open-top-left", "new-message", "new-message-mac-only", "new-message-forward", "live-terminal", "live-screens", "live-attach", "chief-list", "chief-list-placed", "chief-list-cloud-only", "switcher-retry", "switcher-retry-chat", "retry-feed-empty", "retry-feed-filtered-empty", "retry-feed-connecting", "retry-feed-offline", "retry-first-launch-handoff"]).union(feedClosedTabsNames)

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
        // cached list whose refresh failed (the rows stay; no connection text).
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
            try? await Task.sleep(for: .seconds(2.5))
            // The Mac line (#48947): an offline Mac's rows arrive first, folded under its line, while
            // the online Mac's list still loads, so the list's own loading rows take over from the page's.
            let offline = Set(teams.flatMap(\.macs).filter { !$0.isOnline }.map(\.id))
            store.workspaces = rows.filter { offline.contains($0.macID) }
            try? await Task.sleep(for: .seconds(2.5))
            store.workspaces = rows
            for id in macIDs {
                store.macData[id]?.handle(.received(count: rows.filter { $0.macID == id }.count))
            }
        // Leo, 2026-11-24 ("they dont need to know that it's updating before they KNOW it's
        // updating"): every place the app said "Updating…" over rows it already had, held there
        // for QuietUpdatingUITests. The Workspaces list refreshing its team over cached rows
        // (then a workspace's chat catching up with its Mac); Home showing the rows it kept.
        case "retry-workspaces-updating", "retry-chat-updating":
            AgentSessionDirectory.shared.makeSource = { summary in
                var summary = summary
                summary.status = .idle
                return CatchingUpSource(inner: MockAgentSession(summary: summary, richFirstTurn: false, history: true),
                                        hold: .seconds(30))
            }
            shell.store.requestOpen(tabID: "t-claude", in: "ws-cmux")
            shell.tab = .workspaces
            shell.store.teamDataState = .loading
            if name == "retry-chat-updating" {
                await pause(0.6)
                if let ws = shell.store.workspace(id: "ws-cmux") { shell.workspacesPath = [ws] }
            }
        case "retry-home-updating":
            MacHomeFeed.shared.seedStressRows(count: 8, macID: "mac-studio")
            MacHomeFeed.shared.setKeptForDemo()
            shell.store.tracksMacData = true
            shell.store.macConnection["mac-studio"] = .connected
            shell.tab = .home
        case "retry-offline":
            // The phone offline over the cached list: the offline chip, on one line
            // (iOS release bar read-back: "Workspaces offline pill fits one line").
            shell.tab = .workspaces
            shell.store.isOffline = true
        case "retry-feed":
            shell.tab = .feed
            // A failed real refresh is the fixture; no private connection is used.
            FeedStore.shared.actions = nil
            FeedStore.shared.setRefreshErrorForDemo()
        // The Feed's other states, each from one launch argument (a shots step renders them
        // without reaching them live): nothing yet, nothing for the filter, waiting for the Mac,
        // and the phone offline with the events it kept.
        case "retry-feed-empty", "retry-feed-filtered-empty", "retry-feed-connecting":
            shell.tab = .feed
            FeedStore.shared.actions = nil
            FeedStore.shared.replaceAll([])
            if name == "retry-feed-filtered-empty" { FeedStore.shared.filter = .errors }
            FeedStore.shared.syncState = name == "retry-feed-connecting" ? .connecting : .live
        case "retry-feed-offline":
            shell.tab = .feed
            FeedStore.shared.actions = nil
            shell.store.isOffline = true
        case "retry-home-offline":
            // CMUX-489: Home's Mac is not connected; the rows this phone kept show under the
            // top bar (no link is dialed: the mock store marks the Mac's link failed).
            MacHomeFeed.shared.seedStressRows(count: 8, macID: "mac-studio")
            shell.store.tracksMacData = true
            shell.store.macConnection["mac-studio"] = .failed("Can't reach the Mac right now.")
            shell.tab = .home
        case "retry-home-failed":
            // The link is up, but the last read failed: kept rows, no connection text.
            MacHomeFeed.shared.seedStressRows(count: 8, macID: "mac-studio")
            MacHomeFeed.shared.setProblemForDemo("Can't reach the Mac right now.")
            shell.store.tracksMacData = true
            shell.store.macConnection["mac-studio"] = .connected
            shell.tab = .home
        case "retry-home-unreachable-empty", "retry-home-asleep-empty":
            // Nothing kept: Workspaces' empty state ("Can't connect to …", or "… is offline").
            MacHomeFeed.shared.seedStressRows(count: 0, macID: "mac-studio")
            if name == "retry-home-asleep-empty" {
                shell.store.teams = shell.store.teams.map { team in
                    var team = team
                    team.macs = team.macs.map { mac in
                        var mac = mac
                        if mac.id == "mac-studio" { mac.isOnline = false }
                        return mac
                    }
                    return team
                }
            }
            shell.store.tracksMacData = true
            shell.store.macConnection["mac-studio"] = .failed("Can't reach the Mac right now.")
            shell.tab = .home
        case "tailscale-phone-off", "tailscale-mac-off", "tailscale-unreachable", "tailscale-no-answer":
            // Tailscale only (PROTOCOL.md "Tailscale-only links"): the Mac's view says why the tailnet
            // could not carry the dial and what to do, with Retry (mock store, no link dialed).
            let problem: TailscaleProblem = switch name {
            case "tailscale-phone-off": .phoneOff
            case "tailscale-mac-off": .macOff
            case "tailscale-unreachable": .unreachable
            default: .noAnswer
            }
            shell.settings.transport = .tailscale
            MacHomeFeed.shared.seedStressRows(count: 0, macID: "mac-studio")
            shell.store.tracksMacData = true
            shell.store.macConnection["mac-studio"] = .failed("Offline")
            shell.store.macFailure["mac-studio"] = .tailscale(problem)
            if let team = shell.store.activeTeam { shell.macFilter.select(.mac("mac-studio"), in: team.id) }
            shell.tab = .workspaces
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
        case "retry-empty-mac-first-load", "retry-empty-mac-redial":
            // One online Mac with no workspaces (cmux#57410). First load: dialing, no answer yet,
            // the placeholder rows. Redial: it answered empty, then its link drops and redials
            // every 0.7 s, as a153's phone did; the page stays on "No workspaces".
            shell.store.teams = shell.store.teams.map { team in
                var team = team
                team.macs = team.macs.filter { $0.id == "mac-studio" }.map { var mac = $0; mac.isOnline = true; return mac }
                return team
            }
            shell.store.workspaces = []
            shell.store.tracksMacData = true
            shell.store.teamDataState = .loaded
            shell.tab = .workspaces
            shell.store.handleMacData(.connecting, macID: "mac-studio")
            shell.store.macConnection["mac-studio"] = .connecting
            guard name == "retry-empty-mac-redial" else { break }
            shell.store.handleMacData(.received(count: 0), macID: "mac-studio")
            shell.store.macConnection["mac-studio"] = .connected
            for _ in 0..<90 {
                await pause(0.5)
                shell.store.handleMacData(.disconnected(at: Date()), macID: "mac-studio")
                shell.store.handleMacData(.connecting, macID: "mac-studio")
                await pause(0.2)
                shell.store.handleMacData(.received(count: 0), macID: "mac-studio")
            }
        case "retry-terminal":
            shell.terminalTabs.mockDataEnabled = false
            shell.store.requestOpen(tabID: "t-zsh", in: "ws-cmux")
            shell.tab = .workspaces
            if let workspace = shell.store.workspace(id: "ws-cmux") { shell.workspacesPath = [workspace] }
        case "editor": await editor()
        case "rubber": await rubber()
        case "workspaces": await workspaces()
        case "workspaces-reopen": await workspacesReopen()
        case "workspace-open-top-left": await workspaceOpenTopLeft()
        case "chief": await chief()
        case "chief-parity": await chiefParity()
        case "chief-settings": await chiefSettings()
        case "call-scope": await callScope()
        case "call-scope-home":
            ChiefSources.shared.showDemoCloudChief(named: "Atlas")
            shell.tab = .home
        case "home-showcase":
            // Home with a Mac's conversations and no link, for App Store screenshots (`MacHomeFeed.seedShowcaseRows`).
            MacHomeFeed.shared.seedShowcaseRows(
                macID: "mac-studio", chiefConversationID: ChiefSources.shared.mac.conversationID ?? "showcase-chief")
            shell.tab = .home
        case "new-message-forward":
            // A11: Forward from a Chief's select mode opens Home's New Message with the draft
            // (the conversation's own select and Forward paths, driven by its lab verbs).
            ChiefSources.shared.showDemoCloudChief(named: "Atlas", brains: true)
            ChiefSources.shared.mac.macName = "Mac Studio"
            MacHomeFeed.shared.seedNewMessageRows(macID: "mac-studio", macChief: ChiefSources.shared.mac.conversationID)
            shell.tab = .home
            shell.homePath.append(ChiefRoute(place: .cloud))
            await pause(2.5)
            _ = ChiefDemoHook.shared.lab("select theirs")
            await pause(0.8)
            _ = ChiefDemoHook.shared.lab("forward")
        case "new-message", "new-message-mac-only":
            // Home's New Message (verify/new-message): a Cloud Chief (unless Mac-only), the Mac's Chiefs and
            // conversations, and the demo team; real touches open the sheet from the compose button.
            if name == "new-message" { ChiefSources.shared.showDemoCloudChief(named: "Atlas", brains: true) }
            ChiefSources.shared.mac.macName = "Mac Studio"
            // The Mac Chief's row is its session's conversation, as on a real Mac's list.
            MacHomeFeed.shared.seedNewMessageRows(macID: "mac-studio", macChief: ChiefSources.shared.mac.conversationID)
            shell.tab = .home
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
            shell.tab = .home
        case "chief-open":
            // Opens Chief and leaves it to real touches (verify/imsg-parity.sh).
            shell.tab = .home
            shell.homePath.append(ChiefRoute())
        case "ws-terminal": await workspaceTerminal()
        case "ws-terminal-fit":
            if ProcessInfo.processInfo.arguments.contains("-cmux-mobile-reset-fit") {
                UserDefaults.standard.removeObject(forKey: TerminalFitToPhoneMemory.keyPrefix + "zsh")
                UserDefaults.standard.set(false, forKey: CmuxMobilePreferences.Key.terminalFitToPhone)
            }
            // Feed a simulated Mac through the production session choice and title
            // action, including its rebuild and persisted per-program preference.
            shell.terminalTabs.sessionProvider = { _, _ in MockTerminalSession(instantIntro: true) }
            shell.store.requestOpen(tabID: "t-zsh", in: "ws-cmux")
            shell.tab = .workspaces
            await pause(1.0)
            if let ws = shell.store.workspace(id: "ws-cmux") { shell.workspacesPath = [ws] }
        case "ws-terminal-idle":
            // The zsh tab of a workspace, as the app shows it (TabsKit chrome), and nothing scripted after.
            shell.store.requestOpen(tabID: "t-zsh", in: "ws-cmux")
            shell.tab = .workspaces
            await pause(1.0)
            if let ws = shell.store.workspace(id: "ws-cmux") { shell.workspacesPath = [ws] }
        case "ws-chat-idle":
            // The workspace's agent chat tab, as the app shows it, and nothing scripted after
            // (SwipeBackWholePageUITests).
            shell.store.requestOpen(tabID: "t-claude", in: "ws-cmux")
            shell.tab = .workspaces
            await pause(1.0)
            if let ws = shell.store.workspace(id: "ws-cmux") { shell.workspacesPath = [ws] }
        case "ws-terminal-reattach":
            // The zsh tab, attached, then its link drops and stays down past the
            // quiet bound (`QuietStatusGate.threshold`): a reattach that is not a
            // blip (TerminalDockInsetUITests). Reconnect in the page menu ends it.
            shell.store.requestOpen(tabID: "t-zsh", in: "ws-cmux")
            shell.tab = .workspaces
            await pause(1.0)
            if let ws = shell.store.workspace(id: "ws-cmux") { shell.workspacesPath = [ws] }
            await pause(1.5)
            guard let model = shell.terminalTabs.model(forTabID: "t-zsh") else { return }
            model.demoConnection(.reattaching(mac: "Demo Mac"))
            model.reconnect = { [weak model] in model?.demoConnection(.attached) }
        case "ws-terminal-offline-cover":
            // Leo, 2026-11-25 (elevator): "be able to still like interact with the rest of the app
            // with that saved copy". The zsh tab, attached; its Mac goes offline at about 4 s and
            // stays away past the quiet bound (the page keeps the saved copy, the pill says
            // "Mac offline · updated …"); at about 20 s the page's Retry runs and it attaches again.
            shell.store.requestOpen(tabID: "t-zsh", in: "ws-cmux")
            shell.tab = .workspaces
            await pause(1.0)
            if let ws = shell.store.workspace(id: "ws-cmux") { shell.workspacesPath = [ws] }
            await pause(1.5)
            guard let model = shell.terminalTabs.model(forTabID: "t-zsh") else { return }
            model.demoConnection(.offline(mac: "Demo Mac"))
            model.reconnect = { [weak model] in model?.demoConnection(.attached) }
            await pause(16)
            await model.reconnect?()
        case "ws-terminal-saved-copy":
            // Leo, 2026-11-30 (TestFlight, Kumquat "Connecting…"): "this is still the fucked up version of
            // the terminal though". The zsh tab draws live (about 4 s), then waits on its Mac as a
            // relaunched page does: its own last frame kept and the Mac's screen text pushed. The page
            // shows its own frame (the Mac's theme, font and grid), not the plain text.
            shell.store.requestOpen(tabID: "t-zsh", in: "ws-cmux")
            shell.tab = .workspaces
            await pause(1.0)
            if let ws = shell.store.workspace(id: "ws-cmux") { shell.workspacesPath = [ws] }
            await pause(4.0)
            guard let model = shell.terminalTabs.model(forTabID: "t-zsh") else { return }
            model.captureSnapshot()
            let text = model.demoScreenText()
            model.demoConnection(.connecting(mac: "Demo Mac"))
            model.restoreLastFrame(model.snapshot)
            model.cardScreenText = text
        case "ws-terminal-outage":
            // Leo, 2026-11-23: the "Keys typed while your Mac was unreachable were not
            // sent." banner "shows up even when you didnt type into the terminal... it
            // even layout shifts". The zsh tab, attached; the link drops and the
            // session drops input the person never saw typed (keys in flight when the
            // link fell); the link comes back. Then a composer send during a second
            // drop that never reaches the Mac: its text comes back to the composer.
            // TerminalUnsentKeysUITests: no notice row and no composer movement.
            shell.store.requestOpen(tabID: "t-zsh", in: "ws-cmux")
            shell.tab = .workspaces
            await pause(1.0)
            if let ws = shell.store.workspace(id: "ws-cmux") { shell.workspacesPath = [ws] }
            await pause(3.0)
            guard let model = shell.terminalTabs.model(forTabID: "t-zsh") else { return }
            model.demoConnection(.reattaching(mac: "Demo Mac"))
            await pause(1.5)
            model.demoInputDropped(bytes: 3)
            await pause(1.5)
            model.demoConnection(.attached)
            await pause(2.0)
            model.demoConnection(.reattaching(mac: "Demo Mac"))
            await pause(0.5)
            model.demoFillComposer("make test", attachments: false)
            model.send()
            await pause(1.5)
            model.demoInputDropped(bytes: 9)
            await pause(1.5)
            model.demoConnection(.attached)
        case "ws-terminal-composer":
            // The zsh tab with a draft in the composer, for gallery captures
            // of its states: CMUX_MOBILE_DEMO_COMPOSER=short (one line),
            // long (nine lines: the field at its maximum, scrolled to the
            // caret), or attachments (three lines with two photos and a
            // file in the tray, the default).
            shell.store.requestOpen(tabID: "t-zsh", in: "ws-cmux")
            shell.tab = .workspaces
            await pause(0.6)
            guard let ws = shell.store.workspace(id: "ws-cmux") else { return }
            shell.workspacesPath = [ws]
            await pause(1.0)
            guard let model = shell.terminalTabs.model(forTabID: "t-zsh") else { return }
            switch ProcessInfo.processInfo.environment["CMUX_MOBILE_DEMO_COMPOSER"] {
            case "short":
                model.demoFillComposer("Run the tests again please", attachments: false)
            case "long":
                model.demoFillComposer((1...9).map { "Line \($0) of a longer message for the agent" }.joined(separator: "\n"), attachments: false)
            case let mode? where mode.hasPrefix("chars:"):
                // ComposerTypingLagUITests: a long draft (N characters of
                // prose) with two photos attached, focused, caret at its end
                // (Leo, 2026-11-23: typing lag after two pictures attached
                // and removed in a long text).
                // `chars:N:bare`: the same draft with no photos (the control);
                // `:oneline` makes it one paragraph.
                let parts = mode.split(separator: ":")
                let count = parts.count > 1 ? Int(parts[1]) ?? 5_000 : 5_000
                model.demoFillComposer(TerminalModel.demoProse(count, oneParagraph: parts.contains("oneline")), attachments: !parts.contains("bare"), file: false)
                model.focusComposer()
            default:
                model.demoFillComposer("Can you check why the build fails on the\nsecond step? The log is attached, and the\nscreenshots show the error dialog.", attachments: true)
            }
        case "ws-terminal-cancel-send":
            // The zsh tab with a draft and a large video whose upload moves at a fixed
            // pace (CMUX_MOBILE_DEMO_UPLOAD_SECONDS, default 12), so Stop lands partway
            // through the send (TerminalCancelMidSendUITests).
            shell.store.requestOpen(tabID: "t-zsh", in: "ws-cmux")
            shell.tab = .workspaces
            await pause(0.6)
            guard let ws = shell.store.workspace(id: "ws-cmux") else { return }
            shell.workspacesPath = [ws]
            await pause(1.0)
            guard let model = shell.terminalTabs.model(forTabID: "t-zsh") else { return }
            let seconds = ProcessInfo.processInfo.environment["CMUX_MOBILE_DEMO_UPLOAD_SECONDS"].flatMap(Double.init) ?? 12
            model.demoSlowVideoSend(seconds: seconds)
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
        case "live-screens": await liveScreens()
        case "live-attach": await liveAttach()
        case "approve": await approve()
        case "workspace-new": await workspaceNew()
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
        // Keyboard verification (verify/keyboard.md): open a screen and leave
        // it to real touches.
        case "offline-send":
            AgentSessionDirectory.shared.makeSource = { summary in
                var summary = summary
                summary.name = "Offline draft"
                summary.macName = "Mac"
                summary.cwd = "~/project"
                return DisconnectedAgentSource(summary: summary)
            }
            shell.tab = .home
            shell.homePath.append(AgentChatDestination(workspaceID: "ws-cmux", tabID: "t-claude"))
        case "offline-held":
            // A prompt held for a Mac that never answers, back in the composer with the notice
            // the app's own loading-chat source gives it (HeldPromptDemo; a 2 s hold).
            AgentSessionDirectory.shared.makeSource = { summary in
                var summary = summary
                summary.name = "Offline draft"
                summary.macName = "Mac"
                summary.cwd = "~/project"
                return HeldPromptDemo.source(summary: summary)
            }
            shell.tab = .home
            shell.homePath.append(AgentChatDestination(workspaceID: "ws-cmux", tabID: "t-claude"))
        case "disclosure-chat":
            // An idle chat with history: a prompt gets the short turn, whose tool group sits at
            // the bottom while the chat follows it (AgentDisclosureUITests).
            AgentSessionDirectory.shared.makeSource = { summary in
                var summary = summary
                summary.status = .idle
                return MockAgentSession(summary: summary, richFirstTurn: false, history: true)
            }
            shell.tab = .home
            shell.homePath.append(AgentChatDestination(workspaceID: "ws-cmux", tabID: "t-claude"))
        case "switcher-retry", "switcher-retry-chat":
            // The tab grid (or the chat opened from it) on a chat whose last turn failed with
            // Retry with another model offered (Leo, 2026-11-17: the card drew a yellow
            // placeholder where that button is). Quick enough for `shots`' 5 s capture.
            AgentSessionDirectory.shared.makeSource = { summary in
                var summary = summary
                summary.status = .idle
                return FailedLastTurnSource(inner: MockAgentSession(summary: summary, richFirstTurn: false, history: true))
            }
            shell.store.requestOpen(tabID: "t-claude", in: "ws-cmux")
            shell.tab = .workspaces
            await pause(0.6)
            guard let ws = shell.store.workspace(id: "ws-cmux") else { return }
            shell.workspacesPath = [ws]
            await pause(1.2)
            if name == "switcher-retry" { WorkspaceDemoDirector.shared.post(.showGrid(true)) }
        case "slow-history-chat":
            // An existing chat whose Mac answers 4 s late (AgentChatLoadingUITests): the chat
            // shows its loading state, never the new-chat screen, until the history lands.
            AgentSessionDirectory.shared.makeSource = { summary in
                var summary = summary
                summary.status = .idle
                return DelayedHistorySource(inner: MockAgentSession(summary: summary, richFirstTurn: false, history: true),
                                            delay: .seconds(4))
            }
            shell.tab = .home
            shell.homePath.append(AgentChatDestination(workspaceID: "ws-cmux", tabID: "t-claude"))
        case "kbd-chat":
            shell.tab = .home
            shell.homePath.append(AgentChatDestination(workspaceID: "ws-cmux", tabID: "t-claude"))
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
                shell.tab = .home
                shell.homePath.append(AgentChatDestination(workspaceID: "ws-cmux", tabID: "t-claude"))
            }
        case "kbd-feed":
            shell.tab = .feed
        // Voice mode (with CMUX_MOBILE_VOICE_MODE_DEMO=1, the scripted Realtime link): an idle
        // chat with history, or a terminal with its composer open, for VoiceModeUITests to tap
        // the composer's voice button; its scripted prompt goes to the agent for real.
        case "voice-chat":
            AgentSessionDirectory.shared.makeSource = { summary in
                var summary = summary
                summary.status = .idle
                return MockAgentSession(summary: summary, richFirstTurn: false, history: true)
            }
            shell.tab = .home
            shell.homePath.append(AgentChatDestination(workspaceID: "ws-cmux", tabID: "t-claude"))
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
        case _ where Self.feedClosedTabsNames.contains(name): await feedClosedTabs(name)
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
        let intervals = [0.05, 0.1, 0.15, 0.2, 0.3, 0.45]
        // Shown, then hide and show again before the hide ends.
        toggle("show")
        await pause(1.5)
        for interval in intervals {
            toggle("hide")
            await pause(interval)
            toggle("reshow")
            await pause(1.5)
        }
        // Hidden, then show and hide again before the show ends.
        toggle("hide")
        await pause(1.5)
        for interval in intervals {
            toggle("show")
            await pause(interval)
            toggle("rehide")
            await pause(1.5)
        }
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
        tapNewWorkspace()
        await pause(1.2)
        step("pushed \(shell.workspacesPath.last?.title ?? "-")")
        await pause(2.4)
        WorkspaceDemoDirector.shared.post(.exit)
        await pause(1.6)
        step("hold")
        let menu = holdNewWorkspace()
        await pause(3.2)
        menu?.dismissMenu()
        await pause(0.5)
        step("pick claude")
        if let ws = shell.creator.create(start: .agent("claude")) { shell.workspacesPath.append(ws) }
        await pause(3.2)
        WorkspaceDemoDirector.shared.post(.exit)
        await pause(1.4)
        step("hold again")
        let again = holdNewWorkspace()
        await pause(2.4)
        again?.dismissMenu()
        await pause(0.5)
        step("refused")
        shell.mockCreation.failNext = "The Mac refused"
        tapNewWorkspace()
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
    private func newWorkspaceControl() -> UIView? {
        func bars(_ view: UIView) -> [UINavigationBar] {
            (view as? UINavigationBar).map { [$0] } ?? view.subviews.flatMap(bars)
        }
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        for bar in windows.flatMap(bars) where bar.window != nil && !bar.isHidden {
            let items = (bar.topItem?.trailingItemGroups.flatMap(\.barButtonItems) ?? []) + (bar.topItem?.rightBarButtonItems ?? [])
            if let item = items.first(where: { $0.accessibilityLabel == "New Workspace" || $0.title == "New Workspace" })
                ?? items.first(where: { $0.menu != nil && $0.primaryAction != nil }),
               let view = item.value(forKey: "view") as? UIView {
                return view
            }
        }
        return nil
    }

    private func menuInteraction(_ view: UIView) -> UIContextMenuInteraction? {
        if let found = view.interactions.lazy.compactMap({ $0 as? UIContextMenuInteraction }).first { return found }
        for sub in view.subviews { if let found = menuInteraction(sub) { return found } }
        return nil
    }

    private func tapNewWorkspace() {
        let before = shell.workspacesPath.count
        if let control = newWorkspaceControl() as? UIControl {
            step("control \(type(of: control))")
            control.sendActions(for: .primaryActionTriggered)
            if shell.workspacesPath.count == before { control.sendActions(for: .touchUpInside) }
        }
        if shell.workspacesPath.count == before, let ws = shell.creator.create() {
            step("tap fallback")
            shell.workspacesPath.append(ws)
        }
    }

    /// Presents the control's menu as a long press does (DEBUG only: the
    /// interaction's private present-at-location entry point).
    private func holdNewWorkspace() -> UIContextMenuInteraction? {
        guard let control = newWorkspaceControl(), let interaction = menuInteraction(control) else {
            step("hold: no menu interaction")
            return nil
        }
        let selector = NSSelectorFromString("_presentMenuAtLocation:")
        guard interaction.responds(to: selector) else {
            step("hold: no present entry point")
            return nil
        }
        typealias Present = @convention(c) (AnyObject, Selector, CGPoint) -> Void
        let present = unsafeBitCast(interaction.method(for: selector), to: Present.self)
        present(interaction, selector, CGPoint(x: control.bounds.midX, y: control.bounds.midY))
        return interaction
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
        shell.tab = .feed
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

    /// Live end to end (real Mac): the paired Mac's first terminal, with its colors printed in it,
    /// so a capture shows the terminal in that Mac's terminal theme (`cmux_next_pair_e2e.py --theme`).
    /// Why a live demo found no link: no coordinator on the shell, or its focused link's phase.
    private func linkWhy() -> String {
        guard let live = shell.live else { return "the shell has no live coordinator" }
        return "focused \(live.focusedMacID ?? "none"), phase \(live.link.phase)"
    }

    private func liveTerminal() async {
        step("live-terminal start")
        shell.tab = .workspaces
        guard await until(120, { shell.live?.link.phase.isConnected == true }) else { return step("live-terminal no link: \(linkWhy())") }
        guard await until(60, { shell.store.workspaces.contains { $0.tabs.contains { $0.kind == .terminal } } }),
              let ws = shell.store.workspaces.first(where: { $0.tabs.contains { $0.kind == .terminal } }),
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
        model.composerText = #"clear; for i in 0 1 2 3 4 5 6 7; do printf "\e[4${i}m   "; done; printf "\e[0m\n"; "#
            + #"for i in 0 1 2 3 4 5 6 7; do printf "\e[10${i}m   "; done; printf "\e[0m\n"; "#
            + #"printf "\e[31mred \e[32mgreen \e[33myellow \e[34mblue \e[35mmagenta \e[36mcyan \e[1;37mbold\e[0m \e[2mfaint\e[0m\n""#
        model.send()
        await pause(2.5)
        let known = CmuxMobileTerminalThemes.shared.theme(for: ws.macID)?.background ?? "none"
        step("live-terminal theme \(model.hostTheme?.background ?? "none"), known for its Mac \(known), state \(model.debugState)")
        step("live-terminal shown")
    }

    /// Live end to end (real Mac), the pair-e2e rig's screens leg (ask-02dd2cc9ee: "im also getting this in
    /// several screens despite my mac being connected"): with the link up, Home, Workspaces, the Mac's
    /// terminal, Chief and Chief's settings in turn. Each `demo step: live-screens <name> <presence>` line is
    /// the rig's cue to screenshot; `presence` is the one Mac state every screen reads (``MacPresence``).
    private func liveScreens() async {
        step("live-screens start")
        guard await until(120, { shell.live?.link.phase.isConnected == true }) else { return step("live-screens no link") }
        let macID = { shell.store.workspaces.first?.macID ?? shell.store.activeTeam?.macs.first?.id }
        func shown(_ name: String) async {
            await pause(3)
            step("live-screens \(name) \(shell.store.macPresence(macID()))")
            await pause(2.5)  // the rig's screenshot
        }
        shell.tab = .home
        await shown("home")
        shell.tab = .workspaces
        await shown("workspaces")
        if await until(60, { shell.store.workspaces.contains { $0.tabs.contains { $0.kind == .terminal } } }),
           let ws = shell.store.workspaces.first(where: { $0.tabs.contains { $0.kind == .terminal } }),
           let tab = ws.tabs.first(where: { $0.kind == .terminal }) {
            shell.store.requestOpen(tabID: tab.id, in: ws.id)
            shell.workspacesPath = [ws]
            await pause(2)
            WorkspaceDemoDirector.shared.post(.activate(tab.id))
            if let model = shell.terminalTabs.model(forTabID: tab.id) { await until(30) { model.connectionState.isAttached } }
            await shown("terminal")
            shell.workspacesPath = []
        } else {
            step("live-screens no terminal")
        }
        shell.tab = .home
        await pause(1)
        shell.homePath.append(ChiefRoute())
        await shown("chief")
        ChiefDemoHook.shared.openSettings()
        await shown("chief-settings")
        step("live-screens end")
    }

    /// Live end to end (real Mac), the pair-e2e rig's attachment leg: a big video picked into the
    /// first terminal's composer (`-CmuxMobileAttachE2EFile PATH`) uploads to the Mac with progress on
    /// its tile; the rig screenshots at each `demo step: live-attach ...` line. Then the tile is removed
    /// after Stop preserves the draft. The driver sends fresh text and reads its output from the terminal.
    private func liveAttach() async {
        step("live-attach start")
        guard let path = UserDefaults.standard.string(forKey: "CmuxMobileAttachE2EFile") else { return step("live-attach no file") }
        shell.tab = .workspaces
        guard await until(120, { shell.live?.link.phase.isConnected == true }) else { return step("live-attach no link: \(linkWhy())") }
        guard await until(60, { shell.store.workspaces.contains { $0.tabs.contains { $0.kind == .terminal } } }),
              let ws = shell.store.workspaces.first(where: { $0.tabs.contains { $0.kind == .terminal } }),
              let tab = ws.tabs.first(where: { $0.kind == .terminal }) else { return step("live-attach no terminal") }
        shell.store.requestOpen(tabID: tab.id, in: ws.id)
        shell.workspacesPath = [ws]
        await pause(2)
        WorkspaceDemoDirector.shared.post(.activate(tab.id))
        guard await until(30, { shell.terminalTabs.model(forTabID: tab.id) != nil }),
              let model = shell.terminalTabs.model(forTabID: tab.id) else { return step("live-attach no model") }
        await until(30) { model.connectionState.isAttached }
        await pause(1.5)
        // The leg owns the tray: a tile an earlier leg left in this terminal's composer would be
        // `attachments.first` (the upload the waits below watch) and an extra tile after the cancel.
        let stale = model.attachments.count
        while !model.attachments.isEmpty { model.demoRemoveFirstAttachment() }
        step("live-attach ready (\(stale) earlier tile(s) cleared)")
        model.demoAttachVideo(at: URL(fileURLWithPath: path))
        step("live-attach tile added: \(model.attachments.count) attachment(s), \(model.demoUploadState())")
        guard await until(180, { model.demoUploadAcked }) else {
            return step("live-attach no progress: \(model.demoUploadState())")
        }
        step("live-attach progress \(model.demoUploadState())")
        await pause(4)
        step("live-attach progress-later \(model.demoUploadState())")
        await pause(2)
        guard model.demoUploadAcked else { return step("live-attach no in-flight upload to stop") }
        let t0 = ContinuousClock.now
        let draft = "Pending attachment"
        model.composerText = draft
        model.send()
        guard model.isUploading else { return step("live-attach no pending send") }
        model.cancelSend()
        guard !model.isUploading, model.composerText == draft, model.attachments.count == 1,
              model.demoUploadState() == "none" else {
            // Which of the four the cancel missed, so a red run names it (pair-e2e prints this line).
            let kept = model.composerText == draft ? "kept" : "\(model.composerText.count) chars"
            return step("live-attach no cancelled draft: uploading=\(model.isUploading) draft=\(kept) "
                + "attachments=\(model.attachments.count) upload=\(model.demoUploadState())")
        }
        model.demoRemoveFirstAttachment()
        let nonce = String(UUID().uuidString.prefix(8))
        let marker = "attach-\(nonce)"
        // The echoed command line never contains the output marker, even when it wraps.
        model.composerText = "echo attach-'\(nonce)'"
        let free = model.attachments.isEmpty && !model.isUploading
        model.send()
        let ms = (ContinuousClock.now - t0).components.attoseconds / 1_000_000_000_000_000
        guard await until(15, {
            model.demoScreenText()?.split(separator: "\n").contains {
                $0.trimmingCharacters(in: .whitespaces) == marker
            } == true
        }) else { return step("live-attach no terminal-readback") }
        step("live-attach cancelled-and-sent readback=\(marker) attachments=\(model.attachments.count) uploading=\(model.isUploading) composerFree=\(free) text=\(model.composerText.isEmpty ? "sent" : "NOT sent") in \(ms) ms")
        await pause(3)
        step("live-attach after-cancel \(model.demoUploadState())")
        guard await liveAttachImage(model) else { return }
        await pause(3)
        step("live-attach shown")
    }

    /// Uses the existing paired Mac, its terminal and the production image encoder/upload queue.
    /// The rig independently reads the received files and dimensions on the Mac at each step.
    private func liveAttachImage(_ model: TerminalModel) async -> Bool {
        guard let root = UserDefaults.standard.string(forKey: "CmuxMobileAttachE2ERoot") else {
            step("live-attach no image-root"); return false
        }
        let firstDirectory = root + "/picked"
        let sendDirectory = root + "/sent"
        model.composerText = "cd " + ComposerSubmit.shellQuoted(firstDirectory)
        model.send()
        // Two causes, named apart so a red run says which: the terminal never reported the new cwd
        // (the upload destination the pick needs), or the pick itself returned nothing.
        guard await until(30, { model.attachmentSender?.uploadDestination?.cwd == firstDirectory }) else {
            let cwd = model.attachmentSender?.uploadDestination?.cwd ?? "none"
            let sender = model.attachmentSender == nil ? "no sender" : "sender"
            step("live-attach no image-pick: cwd=\(cwd) want=\(firstDirectory) \(sender)"); return false
        }
        guard let original = model.demoPickAttachmentImage() else {
            step("live-attach no image-pick: the pick returned nothing at cwd \(firstDirectory)"); return false
        }
        guard await until(60, {
            guard let tile = model.attachments.first else { return false }
            return model.demoAttachmentProgress(tile)?.stage == .done
        }), let tile = model.attachments.first,
              let progress = model.demoAttachmentProgress(tile),
              let path = progress.macPath,
              path.hasPrefix(firstDirectory + "/"),
              tile.data == original,
              progress.totalBytes > 0, progress.totalBytes < UInt64(original.count),
              !model.isUploading else {
            step("live-attach no image-pretransfer"); return false
        }
        // Send has not been pressed. Both the file and the original must already exist.
        step("live-attach image-ready original=\(original.count) payload=\(progress.totalBytes) confirmed=\(progress.confirmedBytes) sent=\(progress.sentBytes) path=\(path)")

        // Change the real shell's directory while the image stays in the composer. This is
        // direct terminal input, not a fake destination closure; the live tree must observe it.
        var inputFailed = false
        let sent = model.session.sendPasteAndSubmit("cd " + ComposerSubmit.shellQuoted(sendDirectory),
                                                    notSent: { inputFailed = true },
                                                    maybeSent: { inputFailed = true })
        guard sent, await until(30, { model.attachmentSender?.uploadDestination?.cwd == sendDirectory }),
              !inputFailed, model.attachments.first?.data == original else {
            step("live-attach no image-destination-change"); return false
        }
        let nonce = String(UUID().uuidString.prefix(8))
        let marker = "image-" + nonce
        // A shell function accepts the actual path inserted by the composer. Only an existing
        // file in the new folder yields the marker; splitting its literal avoids echo matches.
        let check = "cmux_attachment_check() { [ \"$#\" -eq 1 ] && [ -f \"$1\" ] && "
            + "case \"$1\" in " + ComposerSubmit.shellQuoted(sendDirectory) + "/*) printf '%s%s\\n' 'image-' '"
            + nonce + "';; esac; }; printf '%s%s\\n' 'defined-' '" + nonce + "'"
        let defined = model.session.sendPasteAndSubmit(check,
                                                       notSent: { inputFailed = true },
                                                       maybeSent: { inputFailed = true })
        guard defined, await until(15, {
            model.demoScreenText()?.split(separator: "\n").contains {
                $0.trimmingCharacters(in: .whitespaces) == "defined-" + nonce
            } == true
        }), !inputFailed else { step("live-attach no image-check-command"); return false }
        // A command prefix in the terminal, then the composer's normal attachment-path insertion.
        model.sendText("cmux_attachment_check ")
        model.composerText = ""
        model.sendWithoutReturn()
        guard await until(60, { model.attachments.isEmpty && !model.isUploading }), !inputFailed else {
            step("live-attach no image-send"); return false
        }
        model.session.send(Data([13]))
        guard await until(15, {
            model.demoScreenText()?.split(separator: "\n").contains {
                $0.trimmingCharacters(in: .whitespaces) == marker
            } == true
        }) else { step("live-attach no image-readback"); return false }
        step("live-attach image-sent readback=\(marker) original=\(original.count) destination=\(sendDirectory)")
        // Leave the temporary image folders before the rig removes its received files.
        let rigDirectory = (root as NSString).deletingLastPathComponent
        model.composerText = "cd " + ComposerSubmit.shellQuoted(rigDirectory)
        model.send()
        guard await until(30, { model.attachmentSender?.uploadDestination?.cwd == rigDirectory }) else {
            step("live-attach no image-cleanup-cwd"); return false
        }
        return true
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
        guard let ws = shell.store.workspaces.first(where: { $0.tabs.contains { $0.kind == .agent } }),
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
        shell.tab = .feed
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

    /// Home list, open Chief, send (receipt, Chief's tapback, typing, reply),
    /// tapback Chief's reply, send again, scroll, back to the list.
    private func chief() async {
        let hook = ChiefDemoHook.shared
        shell.tab = .home
        await pause(2.4)
        shell.homePath.append(ChiefRoute())
        await pause(2.6)
        hook.lab("send thanks! what's the status?")
        await pause(6.5)
        // The tapback bar has no lab verb upstream; react through the store.
        hook.react("thumbsup")
        await pause(2.2)
        hook.lab("send yes, allow it")
        await pause(6.5)
        hook.scroll(toTop: true)
        await pause(2.2)
        hook.scroll(toTop: false)
        await pause(1.8)
        if !shell.homePath.isEmpty { shell.homePath.removeLast() }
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
        shell.tab = .home
        await pause(1.5)
        shell.homePath.append(ChiefRoute())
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
        shell.tab = .home
        await pause(1.5)
        shell.homePath.append(ChiefRoute(place: .mac))
        await pause(2.0)
        ChiefDemoHook.shared.openSettings()
        mark("mac chief info")
    }

    private func chiefParity() async {
        let hook = ChiefDemoHook.shared
        shell.tab = .home
        mark("home")
        await pause(2.5)
        // Home's compose opens Chief with the keyboard up (SPEC 1.4).
        mark("compose chief")
        shell.homePath.append(ChiefRoute(focusesComposer: true))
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
        if !shell.homePath.isEmpty { shell.homePath.removeLast() }
        await pause(2.5)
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
        shell.tab = .home
        await pause(2.4)
        mark("chief")
        shell.homePath.append(ChiefRoute())
        await pause(2.4)
        mark("chief send")
        _ = ChiefDemoHook.shared.lab("send thanks! what's the status?")
        await pause(6.0)
        mark("home back")
        if !shell.homePath.isEmpty { shell.homePath.removeLast() }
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
        shell.tab = .feed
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
/// A demo chat that has its rows, then catches up with its Mac for `hold` (a reattach after time
/// away): the kept transcript shows the whole time (``AgentSessionEvent/historyLoading(_:)``).
@MainActor
final class CatchingUpSource: AgentSessionSource {
    let inner: MockAgentSession
    let hold: Duration

    init(inner: MockAgentSession, hold: Duration) {
        self.inner = inner
        self.hold = hold
    }

    var summary: AgentSessionSummary { inner.summary }

    func events() -> AsyncStream<AgentSessionEvent> {
        let (head, rest) = eventsWithHead()
        let (stream, continuation) = AsyncStream<AgentSessionEvent>.makeStream(bufferingPolicy: .unbounded)
        for event in head { continuation.yield(event) }
        Task { @MainActor in
            for await event in rest { continuation.yield(event) }
            continuation.finish()
        }
        return stream
    }

    /// The mock's history is the head (``MockAgentSession/eventsWithHead()``), the catch-up right
    /// after it: the kept transcript is in the chat's first frame.
    func eventsWithHead() -> (head: [AgentSessionEvent], rest: AsyncStream<AgentSessionEvent>) {
        let (head, rest) = inner.eventsWithHead()
        let (stream, continuation) = AsyncStream<AgentSessionEvent>.makeStream(bufferingPolicy: .unbounded)
        let hold = hold
        Task { @MainActor in
            // Demo only: stands in for a Mac that takes `hold` to answer the catch-up.
            try? await Task.sleep(for: hold)
            continuation.yield(.historyLoading(false))
        }
        Task { @MainActor in
            for await event in rest { continuation.yield(event) }
            continuation.finish()
        }
        return (head + [.historyLoading(true)], stream)
    }

    func send(_ intent: AgentClientIntent) { inner.send(intent) }
}
/// A demo chat whose last turn failed on a rate limit, after the mock's history: the error card
/// with Retry and Retry with another model (the mock offers three models).
@MainActor
final class FailedLastTurnSource: AgentSessionSource {
    let inner: MockAgentSession

    init(inner: MockAgentSession) {
        self.inner = inner
    }

    var summary: AgentSessionSummary { inner.summary }

    func events() -> AsyncStream<AgentSessionEvent> {
        let (head, rest) = eventsWithHead()
        let (stream, continuation) = AsyncStream<AgentSessionEvent>.makeStream(bufferingPolicy: .unbounded)
        for event in head { continuation.yield(event) }
        Task { @MainActor in
            for await event in rest { continuation.yield(event) }
            continuation.finish()
        }
        return stream
    }

    /// The mock's history is the head (``MockAgentSession/eventsWithHead()``); the failed turn
    /// follows it.
    func eventsWithHead() -> (head: [AgentSessionEvent], rest: AsyncStream<AgentSessionEvent>) {
        let (head, rest) = inner.eventsWithHead()
        let (stream, continuation) = AsyncStream<AgentSessionEvent>.makeStream(bufferingPolicy: .unbounded)
        Task { @MainActor in
            for await event in rest { continuation.yield(event) }
            continuation.finish()
        }
        Task { @MainActor in
            // Demo only: after the mock's history has replayed.
            try? await Task.sleep(for: .milliseconds(400))
            let at = Date()
            continuation.yield(.batch([
                .userMessage(text: "Merge it once the checks are green", promptId: "p-failed", turnId: "t-failed", attachments: [], at: at),
                .turnStarted(turnId: "t-failed", at: at),
                .turnResult(turnId: "t-failed", status: .failed,
                            errorText: #"API Error: 429 {"type":"error","error":{"type":"rate_limit_error","message":"This request would exceed the rate limit."}}"#,
                            at: at),
            ]))
        }
        return (head, stream)
    }

    func send(_ intent: AgentClientIntent) { inner.send(intent) }
}
#endif
