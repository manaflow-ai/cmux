#if os(iOS) && DEBUG
import CmuxMobileAgentChat
import CmuxMobileModel
import CmuxMobileTerminal
import CmuxMobileWorkspaces
import Foundation
import UIKit

/// `-cmux-mobile-demo closed-*` (ClosedUnderYouUITests, T50): a tab or a workspace the person is
/// using closes on the Mac. Each scene opens the strip workspace (`CMUX_MOBILE_MOCK_STRIP=1`) or
/// the mock's own, puts the page in one state (a draft, the keyboard up, the overview, a sheet,
/// the app in the background), then the Mac closes it the way the live link delivers it: the
/// close event, then the Mac's list without it, on a connected Mac (`macCloses`).
///
/// - `CMUX_MOBILE_DEMO_CLOSE_AFTER`: seconds from the state to the close (default 4). A typing
///   scene closes 1.5 s after the composer holds text instead (its UI test types it).
/// - Not a close (`closed-disconnect`): the link drops, a list without the tab arrives while it is
///   down, and the link comes back with the tab listed again.
extension DemoDriver {
    nonisolated static let closedUnderYouNames: Set<String> = [
        "closed-terminal-typing", "closed-terminal-draft", "closed-terminal-scrolled", "closed-terminal-exit", "closed-terminal-next",
        "closed-chat-composing", "closed-chat-approval", "closed-browser", "closed-browser-find", "closed-overview",
        "closed-workspace-tab", "closed-workspace-page", "closed-workspace-draft", "closed-workspace-rename",
        "closed-workspace-palette", "closed-workspace-newtab", "closed-last-tab", "closed-last-tab-empty",
        "closed-background", "closed-background-workspace", "closed-burst", "closed-reconnecting", "closed-disconnect",
        "closed-this-phone", "closed-agent-home",
    ]

    static let closedMac = "mac-studio"

    func closedUnderYou(_ name: String) async {
        prepareClosedScenes()
        switch name {
        case "closed-terminal-typing", "closed-terminal-draft", "closed-terminal-scrolled", "closed-terminal-exit":
            await openClosedStrip("t-strip-solo")
            guard let model = await terminalModel("t-strip-solo") else { return }
            switch name {
            case "closed-terminal-typing":
                // The UI test taps the composer and types; the Mac closes the tab 1.5 s after.
                // Focus, never a toggle: on a slow host the test's tap can come first, and a
                // toggle would then put the keyboard away under its typing.
                model.focusComposer()
                await closeWhenDrafted { !model.composerText.isEmpty }
            case "closed-terminal-draft":
                model.demoFillComposer("npm run deploy -- --prod", attachments: false)
                await closeAfterState()
            case "closed-terminal-scrolled":
                model.scrollToTop()
                await closeAfterState()
            default:
                // The shell exits (the page says "Process exited"), then the Mac's close-on-exit closes the tab.
                setShellEnded("t-strip-solo", in: "ws-strip")
                await pause(2.0)
                closedStep("process exited")
                macCloses(tabs: ["t-strip-solo"], in: "ws-strip", processExited: true)
                return
            }
            macCloses(tabs: ["t-strip-solo"], in: "ws-strip")
        case "closed-terminal-next":
            // The real pair's case 1: the shown terminal is the first of one pane of three, and
            // the Mac's close lands on the next tab of that pane (a real Mac's page stayed black).
            shapeStripAsOnePane(["t-strip-solo", "t-strip-tests", "t-strip-git"])
            await openClosedStrip("t-strip-solo")
            await closeAfterState()
            macCloses(tabs: ["t-strip-solo"], in: "ws-strip")
        case "closed-chat-composing", "closed-chat-approval":
            useMockChats(waiting: name == "closed-chat-approval")
            await openClosedWorkspace("ws-cmux", tab: "t-claude")
            if name == "closed-chat-composing" {
                await closeWhenDrafted { !(ComposerDraftStore.shared.text(for: Self.draftKey("t-claude")) ?? "").isEmpty }
            } else {
                await closeAfterState()
            }
            macCloses(tabs: ["t-claude"], in: "ws-cmux")
        case "closed-browser", "closed-browser-find":
            // `closed-browser-find`: the UI test opens Find in Page from the page menu meanwhile
            // (it sets CMUX_MOBILE_DEMO_CLOSE_AFTER long enough to).
            await openClosedStrip("t-strip-docs")
            await closeAfterState()
            macCloses(tabs: ["t-strip-docs"], in: "ws-strip")
        case "closed-overview":
            await openClosedStrip("t-strip-solo")
            await pause(1.0)
            WorkspaceDemoDirector.shared.post(.showGrid(true))
            await closeAfterState()
            macCloses(tabs: ["t-strip-solo"], in: "ws-strip")
        case "closed-workspace-tab", "closed-workspace-draft":
            await openClosedStrip("t-strip-solo")
            if name == "closed-workspace-draft", let model = await terminalModel("t-strip-solo") {
                model.focusComposer()
                await closeWhenDrafted { !model.composerText.isEmpty }
            } else {
                await closeAfterState()
            }
            macClosesWorkspace("ws-strip")
        case "closed-workspace-page":
            useMockChats(waiting: false)
            await openClosedWorkspace("ws-cmux", tab: "t-claude")
            await closeAfterState()
            macClosesWorkspace("ws-cmux")
        case "closed-workspace-rename", "closed-workspace-palette", "closed-workspace-newtab":
            await openClosedStrip("t-strip-solo")
            await pause(1.0)
            switch name {
            case "closed-workspace-rename": WorkspaceDemoDirector.shared.post(.rename("t-strip-solo", true))
            case "closed-workspace-palette": WorkspaceDemoDirector.shared.post(.palette(true))
            default: WorkspaceDemoDirector.shared.post(.agentChooser(true))
            }
            await closeAfterState()
            macClosesWorkspace("ws-strip")
        case "closed-last-tab":
            // The Mac closes the workspace's only tab, and with it the workspace (one commit).
            await openClosedWorkspace("ws-design", tab: "t-design")
            await closeAfterState()
            macCloses(tabs: ["t-design"], in: "ws-design", workspaceToo: true)
        case "closed-last-tab-empty":
            // An older Mac (or a Cloud machine's workspace) keeps the emptied workspace.
            await openClosedWorkspace("ws-design", tab: "t-design")
            await closeAfterState()
            macCloses(tabs: ["t-design"], in: "ws-design")
        case "closed-background", "closed-background-workspace":
            await openClosedStrip("t-strip-solo")
            if let model = await terminalModel("t-strip-solo") { model.demoFillComposer("git push --force-with-lease", attachments: false) }
            closedStep("waiting for the background")
            // The UI test sends the app home; the link delivers the close while it is away. It
            // comes as the app enters the background, on the main thread before the app can be
            // suspended (a task that polls for the background may not run again until it returns).
            let tabOnly = name == "closed-background"
            await whenInBackground {
                if tabOnly {
                    macCloses(tabs: ["t-strip-solo"], in: "ws-strip")
                } else {
                    macClosesWorkspace("ws-strip")
                }
                closedStep("closed while in the background")
            }
        case "closed-burst":
            await openClosedStrip("t-strip-solo")
            await closeAfterState()
            macCloses(tabs: ["t-strip-solo"], in: "ws-strip")
            await pause(0.4)
            macClosesWorkspace("ws-strip")
        case "closed-reconnecting":
            // The link drops; the Mac closes the tab while it is down; the list after the redial
            // lacks it (no close event reaches this phone: it was offline when it happened).
            await openClosedStrip("t-strip-solo")
            await closeAfterState()
            shell.store.macConnection[Self.closedMac] = .connecting
            closedStep("link down")
            await pause(3.0)
            shell.store.macConnection[Self.closedMac] = .connected
            publishWithout(tabs: ["t-strip-solo"], in: "ws-strip")
            closedStep("relinked; the list lacks t-strip-solo")
        case "closed-disconnect":
            // Not a close: the Mac goes away (asleep), a partial list comes while it is down, and the
            // Mac comes back with the tab still there. Nothing may move.
            await openClosedStrip("t-strip-solo")
            let before = shell.store.workspaces.filter { $0.macID == Self.closedMac }
            await closeAfterState()
            shell.store.macConnection[Self.closedMac] = .failed("The Mac is asleep.")
            closedStep("link down")
            publishWithout(tabs: ["t-strip-solo"], in: "ws-strip")
            await pause(15.0)
            shell.store.macConnection[Self.closedMac] = .connecting
            await pause(1.0)
            shell.store.macConnection[Self.closedMac] = .connected
            shell.store.replaceWorkspaces(macID: Self.closedMac, with: before)
            closedStep("relinked with the tab")
        case "closed-this-phone":
            // This phone closes the tab itself (its page menu's Close Tab): no notice is due.
            await openClosedStrip("t-strip-solo")
            await closeAfterState()
            WorkspaceDemoDirector.shared.post(.close("t-strip-solo"))
            closedStep("closed here")
        case "closed-agent-home":
            // An agent chat opened over the Chief tab's root (not inside its workspace; Home's list
            // until the first tab became Chief, 2026-12-06), a reply drafted (the UI test types it
            // meanwhile); its tab closes.
            useMockChats(waiting: false)
            shell.tab = .chief
            shell.chiefPath.append(AgentChatDestination(workspaceID: "ws-cmux", tabID: "t-claude"))
            await closeAfterState()
            macCloses(tabs: ["t-claude"], in: "ws-cmux")
        default:
            break
        }
        closedStep("\(name) done")
    }

    // MARK: Setup

    /// Neutral Mac names (public captures), a connected Mac, and no drafts left from an earlier run.
    private func prepareClosedScenes() {
        shell.store.teams = shell.store.teams.map { team in
            var team = team
            team.macs = team.macs.map { mac in
                var mac = mac
                if mac.id == Self.closedMac { mac.name = "Mac Studio" }
                return mac
            }
            return team
        }
        shell.store.macConnection[Self.closedMac] = .connected
        for tab in ["t-strip-solo", "t-claude", "t-strip-docs", "t-design"] { ComposerDraftStore.shared.clear(Self.draftKey(tab)) }
    }

    static func draftKey(_ tab: String) -> String { ComposerDraftStore.key(macID: closedMac, tabID: tab) }

    /// The strip workspace as `ids` alone, in one pane, in that order.
    private func shapeStripAsOnePane(_ ids: [String]) {
        guard let index = shell.store.workspaces.firstIndex(where: { $0.id == "ws-strip" }) else { return }
        var workspace = shell.store.workspaces[index]
        workspace.tabs = ids.compactMap { id in workspace.tabs.first { $0.id == id } }
        workspace.activeTabID = ids.first
        workspace.layout = WorkspaceLayout(screens: [WorkspaceLayout.Screen(id: 1, isActive: true, panes: [
            WorkspaceLayout.Pane(id: 1, tabIDs: ids, activeTabID: ids.first, isFocused: true),
        ], root: .pane(1))])
        shell.store.replaceWorkspaces(macID: Self.closedMac,
                                      with: shell.store.workspaces.filter { $0.macID == Self.closedMac }.map { $0.id == workspace.id ? workspace : $0 })
    }

    private func openClosedStrip(_ tab: String) async {
        await openClosedWorkspace("ws-strip", tab: tab)
    }

    private func openClosedWorkspace(_ id: String, tab: String) async {
        shell.store.requestOpen(tabID: tab, in: id)
        shell.tab = .workspaces
        await pause(1.0)
        guard let workspace = shell.store.workspace(id: id) else { return closedStep("no workspace \(id)") }
        shell.workspacesPath = [workspace]
        await pause(1.5)
        closedStep("opened \(id)/\(tab)")
    }

    private func terminalModel(_ tab: String) async -> TerminalModel? {
        for _ in 0..<20 {
            if let model = shell.terminalTabs.model(forTabID: tab) { return model }
            await pause(0.25)
        }
        closedStep("no terminal model for \(tab)")
        return nil
    }

    private func useMockChats(waiting: Bool) {
        AgentSessionDirectory.shared.makeSource = { summary in
            var summary = summary
            summary.status = waiting ? .waiting : .idle
            return MockAgentSession(summary: summary, richFirstTurn: false, history: true)
        }
    }

    private func setShellEnded(_ tab: String, in workspaceID: String) {
        var rows = shell.store.workspaces.filter { $0.macID == Self.closedMac }
        guard let w = rows.firstIndex(where: { $0.id == workspaceID }), let t = rows[w].tabs.firstIndex(where: { $0.id == tab }) else { return }
        rows[w].tabs[t].shellEnded = true
        shell.store.replaceWorkspaces(macID: Self.closedMac, with: rows)
        shell.terminalTabs.model(forTabID: tab)?.shellEnded = true
    }

    // MARK: Timing (recording pace, not synchronization)

    private func closeAfterState() async {
        let seconds = Double(ProcessInfo.processInfo.environment["CMUX_MOBILE_DEMO_CLOSE_AFTER"] ?? "") ?? 4
        closedStep("state set; closing in \(seconds) s")
        await pause(seconds)
    }

    /// The UI test types into the composer: the Mac closes the tab 1.5 s after it holds text
    /// (at most 25 s from now, so a scene run by hand still closes).
    private func closeWhenDrafted(_ drafted: () -> Bool) async {
        closedStep("waiting for a draft")
        let deadline = Date().addingTimeInterval(25)
        while !drafted(), Date() < deadline { await pause(0.25) }
        await pause(1.5)
    }

    /// Runs `body` as the app enters the background (`didEnterBackgroundNotification`, on main),
    /// then returns; after 40 s without one, returns without running it.
    private func whenInBackground(_ body: @escaping @MainActor @Sendable () -> Void) async {
        final class Observer: @unchecked Sendable { var token: NSObjectProtocol? }
        let observer = Observer()
        await withCheckedContinuation { (entered: CheckedContinuation<Void, Never>) in
            // Each path takes the token on main first: the continuation resumes once.
            observer.token = NotificationCenter.default.addObserver(
                forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
            ) { _ in
                MainActor.assumeIsolated {
                    guard let token = observer.token else { return }
                    observer.token = nil
                    NotificationCenter.default.removeObserver(token)
                    body()
                    entered.resume()
                }
            }
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(40))
                guard let token = observer.token else { return }
                observer.token = nil
                NotificationCenter.default.removeObserver(token)
                closedStep("no background within 40 s")
                entered.resume()
            }
        }
    }

    // MARK: The Mac's close, as the live link delivers it

    /// The Mac closes `tabs` of `workspaceID` (and the workspace too): the close event, then the
    /// Mac's list without them, on a connected Mac.
    func macCloses(tabs: Set<String>, in workspaceID: String, workspaceToo: Bool = false, processExited: Bool = false) {
        closedStep("mac closes \(tabs.sorted().joined(separator: ",")) in \(workspaceID)\(workspaceToo ? " and the workspace" : "")")
        shell.store.noteClosed(
            macID: Self.closedMac,
            tabs: Dictionary(uniqueKeysWithValues: tabs.map { ($0, workspaceID) }),
            workspaces: workspaceToo ? [workspaceID] : [],
            exited: processExited ? tabs : []
        )
        if workspaceToo {
            publishWithout(workspace: workspaceID)
        } else {
            publishWithout(tabs: tabs, in: workspaceID)
        }
    }

    func macClosesWorkspace(_ id: String) {
        closedStep("mac closes workspace \(id)")
        let tabs = shell.store.workspace(id: id)?.tabs.map(\.id) ?? []
        shell.store.noteClosed(macID: Self.closedMac, tabs: Dictionary(uniqueKeysWithValues: tabs.map { ($0, id) }), workspaces: [id])
        publishWithout(workspace: id)
    }

    private func publishWithout(tabs: Set<String>, in workspaceID: String) {
        var rows = shell.store.workspaces.filter { $0.macID == Self.closedMac }
        guard let w = rows.firstIndex(where: { $0.id == workspaceID }) else { return }
        rows[w].tabs.removeAll { tabs.contains($0.id) }
        shell.store.replaceWorkspaces(macID: Self.closedMac, with: rows)
    }

    private func publishWithout(workspace id: String) {
        let rows = shell.store.workspaces.filter { $0.macID == Self.closedMac && $0.id != id }
        shell.store.replaceWorkspaces(macID: Self.closedMac, with: rows)
    }

    private func closedStep(_ line: String) {
        print("demo step: closed \(line)")
    }
}
#endif
