#if os(iOS)
import CmuxMobileAgentChat
import CmuxMobileDesign
import CmuxMobileModel
import CmuxTabsKit
import Foundation
import SwiftUI

/// A tab picked in the paged strip's New Tab menu opens at once (Aziz, 2026-12-01: "always warm so
/// that the user experiences no delay when they open a new tab"). It is a tab of this phone first,
/// under a local id (`WorkspaceTab.provisionalIDPrefix`), with its real page: a chat's composer up,
/// a terminal's key row and keyboard, a browser's address field. The Mac makes its tab meanwhile;
/// when it comes, it takes the local tab's place: the page, its composer and its row stay the same
/// views (`TabsKitTab.viewID`), so nothing on screen moves. What was typed or sent meanwhile goes
/// to the Mac's tab then. If the Mac refuses, nothing is drawn over the tab (Aziz, I37: no card,
/// alert or toast): a chat stays a new chat, ready to type, as a failed start leaves the Mac's New
/// Tab page; what was sent comes back to its composer with the Mac's reason, and Send asks again.
/// A terminal the Mac refused closes; a browser tab stays this phone's page (I17).
///
/// Only with the paged strip (Settings › Horizontal Tabs) and `devswitch.tabs.newTabNow` on (the
/// default); off, a pick waits for the Mac as before.
extension WorkspaceTabsSource {
    /// `on`: a New Tab pick opens a local tab at once and the Mac's takes it over. `off`: the pick
    /// waits for the Mac's tab.
    public nonisolated static let newTabNowKey = "devswitch.tabs.newTabNow"

    /// One tab opened here before the Mac made it.
    struct NewTabNow {
        var option: TabsKitNewTabOption
        var tab: WorkspaceTab
        /// When it was picked (system uptime, as `WorkspaceTabsSource.uptime`; read here directly,
        /// since that one is main-actor isolated and this default is not).
        var pickedAt = ProcessInfo.processInfo.systemUptime
        /// The tab on screen when it was picked: its pane is the new tab's in the strip until the
        /// Mac lists the tab in a pane.
        var from: String?
        /// Prompts sent to the chat before the Mac's chat existed, in order.
        var prompts: [(text: String, attachments: [AgentAttachment])] = []
        /// The chat's local source (a chat), which gives prompts back on a refusal.
        var chat: PendingTabAgentSource?
        /// Whether the Mac is being asked for the tab now (a refused chat's next send asks again).
        var asking = false
        /// A browser address the person went to before the Mac's tab existed (a streamed page
        /// loads it on the Mac then; a local page already loaded it).
        var address: String?
    }

    /// Whether a pick opens a local tab at once (`newTabNowKey`, the paged strip on; `newTabNowOn`).
    var opensNewTabsNow: Bool { newTabNowOn() }

    /// ``opensNewTabsNow`` as the app's settings have it.
    nonisolated static func opensNewTabsNowInSettings() -> Bool {
        let defaults = UserDefaults.standard
        let strip = defaults.object(forKey: CmuxMobilePreferences.Key.horizontalTabs) as? Bool
            ?? CmuxMobilePreferences.defaultHorizontalTabs
        return Self.opensNewTabsNow(in: defaults, stripOn: strip)
    }

    /// The switch as the tabs read it: on unless `devswitch.tabs.newTabNow` is `off`, and only
    /// with the paged strip (the catalog's entry is checked against this).
    public nonisolated static func opensNewTabsNow(in defaults: UserDefaults, stripOn: Bool) -> Bool {
        stripOn && defaults.string(forKey: newTabNowKey) != "off"
    }

    /// The kind a pick opens at once: a new chat, terminal or browser tab. The others ask first (a
    /// sheet), launch something else, or say why they can't.
    static func openableNow(_ option: TabsKitNewTabOption) -> WorkspaceTab.Kind? {
        if option.id == "agent" || option.id.hasPrefix("agent:") { return .agent }
        if option.id == "terminal" { return .terminal }
        if option.id == "browser" { return .browser }
        return nil
    }

    /// Opens `option`'s tab here now and asks the Mac for it. Returns the local id.
    @discardableResult
    func openNewTabNow(_ option: TabsKitNewTabOption, kind: WorkspaceTab.Kind) -> String? {
        guard let workspace = listedWorkspace else { return nil }
        let id = WorkspaceTab.provisionalIDPrefix + UUID().uuidString.prefix(8).lowercased()
        TabLaunchTrace.shared.begin(id, kind: kind == .agent ? "agent" : kind == .terminal ? "terminal" : "browser")
        let tab: WorkspaceTab = switch kind {
        case .agent:
            WorkspaceTab(id: id, kind: .agent, title: Self.agentName(option), subtitle: "New session",
                         harness: Self.harness(option))
        case .terminal:
            WorkspaceTab(id: id, kind: .terminal, title: "Terminal", subtitle: workspace.directory)
        default:
            WorkspaceTab(id: id, kind: .browser, title: "New Tab")
        }
        if newTabsNowBaseline == nil { newTabsNowBaseline = Set(workspace.tabs.map(\.id)) }
        newTabsNow[id] = NewTabNow(option: option, tab: tab, from: selectedTabID ?? activeTabID)
        newTabsNowOrder.append(id)
        tabsLog.info("new tab \(id, privacy: .public) (\(option.id, privacy: .public)) opened here; asking \(self.macName, privacy: .public)")
        switch kind {
        case .agent:
            // A new chat, ready to type; what is sent waits for the Mac's chat.
            // Its picker shows the Mac's choices for the chat's agent at once (the last kept, then the Mac's),
            // on the model the pick named (another agent's model picked in a started chat).
            let picker = AgentSessionDirectory.shared.newChatPicker?(workspace.macID, Self.harness(option))
            if case .agent(let start) = Self.kind(of: option) { picker?.preset(start) }
            let source = PendingTabAgentSource(summary: AgentSessionSummary(
                id: id, name: "New session", harness: tab.harness ?? "claude", agentName: tab.title,
                cwd: workspace.directory, workspaceTitle: workspace.title, macName: macName, branch: workspace.branch,
                status: .idle, macID: workspace.macID),
                picker: picker)
            source.onPrompt = { [weak self] text, attachments in
                guard let self, self.newTabsNow[id] != nil else { return }
                TabLaunchTrace.shared.mark(id, "send")
                self.newTabsNow[id]?.prompts.append((text, attachments))
                // The Mac refused the chat before: this send asks again, as the Mac's New Tab page
                // starts its chat on Send.
                if self.newTabsNow[id]?.asking == false { self.askMac(for: id) }
            }
            newTabsNow[id]?.chat = source
            sessions.adopt(AgentChatStore(source: source), id: id, macID: workspace.macID)
            surface(id).composerFocused = true
        case .browser:
            openLocalBrowser(id)
            addressEditingRequest = id
        default:
            break
        }
        refreshTabs()
        activate(id)
        // Drawn on the next frame: the run loop's next turn is after this one's commit.
        DispatchQueue.main.async { TabLaunchTrace.shared.mark(id, "visible") }
        if kind == .terminal, let tab = workspaceTab(id), let listed = listedWorkspace { terminal.focusInput(for: tab, in: listed) }
        askMac(for: id)
        return id
    }

    /// Asks the Mac for the local tab `id`'s tab; binds it when it comes, else ``refusedNewTabNow(_:reason:)``.
    func askMac(for id: String) {
        guard let pending = newTabsNow[id], !pending.asking else { return }
        newTabsNow[id]?.asking = true
        newTabNowRefusals[id] = nil
        Task { @MainActor [weak self] in
            guard let self else { return }
            let made = await self.requestTab(pending.option, openingAs: id)
            guard self.newTabsNow[id] != nil else { return }
            self.newTabsNow[id]?.asking = false
            if made == nil {
                // The Mac's reason when it gave one (`requestTab` put it there), else a plain line.
                let reason = self.newTabNowRefusals.removeValue(forKey: id) ?? "\(self.macName) didn't start this chat."
                self.refusedNewTabNow(id, reason: reason)
            }
        }
    }

    /// The Mac did not make the local tab `id`'s tab. Nothing is drawn over it: a chat gives what
    /// was sent back to its composer with `reason` (its one line over the composer, as the Mac's New
    /// Tab page shows a failed start) and stays ready to type, its next send asking again; a
    /// terminal closes and the tab it was picked over shows; a browser stays this phone's page.
    func refusedNewTabNow(_ id: String, reason: String) {
        guard let pending = newTabsNow[id] else { return }
        tabsLog.error("new tab \(id, privacy: .public) refused on \(self.macName, privacy: .public): \(reason, privacy: .public)")
        CmuxMobileTheme.standard.haptics.error()
        switch pending.tab.kind {
        case .agent:
            newTabsNow[id]?.prompts = []
            pending.chat?.giveBack(reason: reason)
        case .terminal:
            dropNewTabNow(id)
        default:
            break
        }
    }

    /// A tab opened here closes before the Mac made it, and the tab it was picked over shows.
    func dropNewTabNow(_ id: String) {
        guard let pending = newTabsNow.removeValue(forKey: id) else { return }
        newTabsNowOrder.removeAll { $0 == id }
        newTabNowRefusals[id] = nil
        if newTabsNow.isEmpty { newTabsNowBaseline = nil }
        surfacesDrop(id)
        if selectedTabID == id { selectedTabID = pending.from }
        refreshTabs()
    }

    /// The Mac made the local tab `id`'s tab: it takes the local tab's place and views.
    func bindNewTabNow(_ id: String, to tab: WorkspaceTab) {
        guard let pending = newTabsNow.removeValue(forKey: id) else { return }
        newTabsNowOrder.removeAll { $0 == id }
        newTabNowRefusals[id] = nil
        let real = tab.id
        TabLaunchTrace.shared.alias(real, to: id)
        TabLaunchTrace.shared.mark(id, "bound")
        newTabViewIDs[real] = id
        if let from = pending.from { newTabPanes[real] = from }
        removedHere.insert(id)
        // The chat's composer (its text, focus and attachments) is the Mac's chat's from now on.
        moveSurface(from: id, to: real)
        // The terminal's host, page and key row; what was typed goes to the Mac's terminal.
        if let workspace = listedWorkspace { terminal.rebind(from: id, to: tab, in: workspace) }
        // The browser's page: a local page stays this tab's; a streamed one is the Mac's.
        moveLocalBrowser(from: id, to: real)
        if selectedTabID == id { selectedTabID = real }
        if addressEditingRequest == id { addressEditingRequest = real }
        if newTabsNow.isEmpty { newTabsNowBaseline = nil }
        refreshTabs()
        store.noteOpened(tabID: real, in: workspaceID)
        let ms = Int((Self.uptime - pending.pickedAt) * 1000)
        tabsLog.notice("new tab \(id, privacy: .public) is the Mac's \(real, privacy: .public) \(ms, privacy: .public) ms after the pick")
        // What was picked and sent while it waited: the picks first, so the first message runs with them.
        let picks = pending.chat?.picker?.pickIntents ?? []
        if tab.kind == .agent, !pending.prompts.isEmpty || !picks.isEmpty, let workspace = listedWorkspace {
            let chat = chatStore(tab, workspace)
            for intent in picks { chat.replayPick(intent) }
            for prompt in pending.prompts { chat.send(prompt: prompt.text, attachments: prompt.attachments) }
        }
        if tab.kind == .browser, let address = pending.address, streamed.isLive {
            navigate(real, to: address)
            tabsLog.notice("replayed address \(address, privacy: .public) on the Mac's \(real, privacy: .public)")
        }
    }

    /// The list as the person sees it while local tabs wait: each local tab at the end, and a tab
    /// the Mac lists before its answer names it (a live Mac's list can come first) left out until
    /// then, so the strip never shows the same new tab twice.
    func withNewTabsNow(_ published: Workspace?) -> Workspace? {
        guard var workspace = published, !newTabsNowOrder.isEmpty else { return published }
        if let baseline = newTabsNowBaseline {
            let early = workspace.tabs.filter { !baseline.contains($0.id) && newTabViewIDs[$0.id] == nil }
            for tab in early where newTabsHiddenLogged.insert(tab.id).inserted {
                tabsLog.notice("tab \(tab.id, privacy: .public) listed by the Mac before its answer; hidden until then")
            }
            workspace.tabs.removeAll { !baseline.contains($0.id) && newTabViewIDs[$0.id] == nil }
        }
        for id in newTabsNowOrder {
            if let pending = newTabsNow[id], !workspace.tabs.contains(where: { $0.id == id }) { workspace.tabs.append(pending.tab) }
        }
        return workspace
    }

    /// The local tab a Mac tab took over (its views keep that identity), else nil.
    func newTabViewID(_ id: String) -> String? { newTabViewIDs[id] }

    /// A tab opened here (waiting, or the Mac's tab that took one over) whose pane the Mac has
    /// not listed yet: the pane of the tab it was picked over.
    func newTabPane(_ id: String) -> String? {
        if let pending = newTabsNow[id] { return pending.from }
        return newTabPanes[id]
    }

    /// Tabs opened here whose pane is that of `from`'s tab, in the order they opened.
    func newTabsOpened(over ids: [String]) -> [String] {
        let set = Set(ids)
        var opened = newTabsNowOrder.filter { newTabsNow[$0]?.from.map(set.contains) == true }
        opened += newTabPanes.filter { set.contains($0.value) && !set.contains($0.key) }.map(\.key).sorted()
        return opened
    }

    /// The address field of a browser tab opened here opens for typing once, as its page shows.
    public func takeAddressEditingRequest(for id: TabsKitTab.ID) -> Bool {
        guard addressEditingRequest == id else { return false }
        addressEditingRequest = nil
        return true
    }

    /// A browser address the person went to while the tab waited: kept for the Mac's tab.
    func noteNewTabAddress(_ id: String, _ text: String) {
        newTabsNow[id]?.address = text
    }

    #if DEBUG
    /// Once per launch.
    private static var newTabProbeStarted = false

    /// `CMUX_MOBILE_NEWTAB_PROBE=agent,terminal,browser:https://example.com/` (the live pair rig's
    /// new-tab leg and `scripts/cmux-next/ios-tab-launch-bench.py`; needs `-cmux-strip-probe`): once
    /// the Mac can open tabs, each kind is picked as the New Tab menu picks it, an address goes to a
    /// browser tab at once (before its Mac made it), a chat gets its first message
    /// `CMUX_MOBILE_NEWTAB_TYPE_MS` after the pick (`CMUX_MOBILE_NEWTAB_PROMPT`), and the next pick
    /// waits until the last launch ended (``probeLaunch``); `CMUX_MOBILE_NEWTAB_REPEAT` runs the list
    /// again. Every step is a `notice` line, and ``TabLaunchTrace`` lines time each launch.
    func runNewTabProbe() {
        guard let spec = ProcessInfo.processInfo.environment["CMUX_MOBILE_NEWTAB_PROBE"], !Self.newTabProbeStarted else { return }
        Self.newTabProbeStarted = true
        let steps = spec.split(separator: ",").map(String.init)
        Task { @MainActor [weak self] in
            var last = ""
            for _ in 0..<240 {
                guard let self else { return }
                let macID = self.listedWorkspace?.macID
                let kinds = macID.flatMap { id in self.creator.map { $0.backend.tabKinds(on: id) } } ?? []
                // What the picks wait on, each change: a page whose Mac never served showed nothing (run f0d0797d).
                let state = "Mac \(macID?.prefix(8) ?? "none"), can manage "
                    + "\(macID.flatMap { id in self.creator.map { $0.backend.canManage(on: id) } } ?? false), kinds \(kinds.count)"
                if state != last {
                    tabsLog.notice("newtab-probe page: \(state, privacy: .public)")
                    last = state
                }
                if !kinds.isEmpty { break }
                try? await Task.sleep(for: .milliseconds(250))
            }
            try? await Task.sleep(for: .seconds(3))
            let env = ProcessInfo.processInfo.environment
            // A chat's first message goes this long after the pick, as a person types it (0: at once).
            let typing = Int(env["CMUX_MOBILE_NEWTAB_TYPE_MS"] ?? "") ?? 1500
            let prompt = env["CMUX_MOBILE_NEWTAB_PROMPT"] ?? "Reply with only the word OK."
            let rounds = max(1, Int(env["CMUX_MOBILE_NEWTAB_REPEAT"] ?? "") ?? 1)
            for round in 1...rounds {
                for step in steps {
                    guard let self else { return }
                    await self.probeLaunch(step, round: round, typing: typing, prompt: prompt)
                    try? await Task.sleep(for: .seconds(3))
                }
            }
            tabsLog.notice("newtab-probe end")
            // On stdout too: the bench reads `devicectl --console`, which shows no os_log lines.
            print("newtab-probe end")
        }
    }

    /// One pick of the probe: `kind` (a New Tab option id; `browser:ADDRESS` also goes to ADDRESS
    /// at once), then for a chat its first message `typing` ms after the pick, then a wait for
    /// what the launch ends on: a chat's agent reading it, a terminal's first output, a tab bound.
    private func probeLaunch(_ step: String, round: Int, typing: Int, prompt: String) async {
        let browser = step.hasPrefix("browser:")
        let kind = browser ? "browser" : step
        let address = browser ? String(step.dropFirst("browser:".count)) : nil
        let before = Set(newTabsNowOrder)
        tabsLog.notice("newtab-probe \(kind, privacy: .public) picking (round \(round, privacy: .public)); at once \(self.opensNewTabsNow, privacy: .public)")
        NotificationCenter.default.post(name: TabsKitStripProbe.pickNotification, object: nil, userInfo: ["option": kind])
        var picked: String?
        for _ in 0..<60 where picked == nil {
            picked = newTabsNowOrder.first { !before.contains($0) }
            if picked == nil { try? await Task.sleep(for: .milliseconds(5)) }
        }
        guard let id = picked else {
            tabsLog.notice("newtab-probe \(kind, privacy: .public) opened no tab here")
            try? await Task.sleep(for: .seconds(8))
            return
        }
        tabsLog.notice("newtab-probe \(kind, privacy: .public) picked as \(id, privacy: .public) active \(self.activeTabID == id, privacy: .public)")
        if let address {
            navigate(id, to: address)
            tabsLog.notice("newtab-probe went to \(address, privacy: .public) on \(id, privacy: .public) before its Mac made it")
        }
        let chat = Self.openableNow(TabsKitNewTabOption(id: kind, title: "", systemImage: "", kind: .terminal)) == .agent
        if chat {
            try? await Task.sleep(for: .milliseconds(typing))
            probeSend(id, prompt)
        }
        let until: String = chat ? "agent_read" : kind == "terminal" ? "terminal_output" : "bound"
        for _ in 0..<(chat ? 600 : 200) where TabLaunchTrace.shared.steps(id)[until] == nil {
            try? await Task.sleep(for: .milliseconds(100))
        }
        let steps = TabLaunchTrace.shared.steps(id).sorted { $0.value < $1.value }.map { "\($0.key)=\($0.value)" }
        tabsLog.notice("newtab-probe \(kind, privacy: .public) done \(id, privacy: .public): \(steps.joined(separator: " "), privacy: .public)")
        print("newtab-probe done \(kind) \(id) \(steps.joined(separator: " "))")
    }

    /// Sends `text` in the chat the probe opened as `id`, as its composer's Send does: the local
    /// chat's while the Mac's has not taken it over, else the Mac's.
    private func probeSend(_ id: String, _ text: String) {
        guard let workspace = listedWorkspace else { return }
        if newTabsNow[id] != nil, let store = sessions.existingStore(id: id, macID: workspace.macID) {
            _ = store.send(prompt: text)
        } else if let real = newTabViewIDs.first(where: { $0.value == id })?.key, let tab = workspaceTab(real) {
            _ = chatStore(tab, workspace).send(prompt: text)
        } else {
            tabsLog.notice("newtab-probe found no chat to send in for \(id, privacy: .public)")
        }
    }
    #endif

    private static func harness(_ option: TabsKitNewTabOption) -> String? {
        guard option.id.hasPrefix("agent:") else { return nil }
        let rest = option.id.dropFirst("agent:".count)
        let harness = rest.split(separator: "|", omittingEmptySubsequences: false).first.map(String.init) ?? ""
        return harness.isEmpty ? nil : harness
    }

    private static func agentName(_ option: TabsKitNewTabOption) -> String {
        switch harness(option) {
        case "codex": "Codex"
        case let name?: name.capitalized
        case nil: "Claude"
        }
    }
}

#endif
