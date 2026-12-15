#if os(iOS)
import CmuxMobileChief
import CmuxMobileFeed
import CmuxMobileLive
import CmuxMobileModel
import CmuxMobileWidgets
import Foundation
import Observation
import WidgetKit

/// Connects Agent Widgets (CmuxMobileWidgets) to the live app: keeps the widgets' data
/// snapshot current from the workspaces, Chief and the Feed, hands the creation chat an
/// agent (Chief), and answers the widgets' `cmux.ask` prompts while the app runs.
@MainActor
final class AgentWidgetsBridge {
    static let shared = AgentWidgetsBridge()

    private weak var shell: ShellModel?
    private var watching = false
    private var pendingWrite: Task<Void, Never>?
    private var answering = false

    func install(shell: ShellModel) {
        self.shell = shell
        let host = AgentWidgetsHost.shared
        host.snapshot = { [weak self] in self?.currentSnapshot() ?? WidgetStore.shared.snapshot() }
        host.answerPendingAsks = { [weak self] in self?.answerPendingAsks() }
        refreshAuthor()
        installWidgetPush()
        #if DEBUG
        host.seedStartersIfAsked()
        #endif
        guard !watching else { return }
        watching = true
        watch()
        writeSoon()
    }

    /// Chief writes widgets: the Mac's when it is connected, else Cloud Chief. Mock mode
    /// gets the canned author so the creation flow runs with no Mac.
    func refreshAuthor() {
        let host = AgentWidgetsHost.shared
        if shell?.mockMode == true {
            host.author = DemoWidgetAuthor()
            return
        }
        #if DEBUG
        if host.launchedForDemo {
            host.author = DemoWidgetAuthor()
            return
        }
        #endif
        let sources = ChiefSources.shared
        if sources.mac.isConnected {
            host.author = ChiefWidgetAuthor(session: sources.mac, name: sources.mac.identity.title)
        } else if sources.cloud.isConnected {
            host.author = ChiefWidgetAuthor(session: sources.cloud, name: sources.cloud.identity.title)
        } else {
            host.author = nil
        }
    }

    /// The app is going to the background or coming back: write the snapshot now.
    func scenePhaseChanged(active: Bool) {
        writeNow()
        if active {
            answerPendingAsks()
            // WidgetKit may have handed the extension a new push token while the app was away.
            WidgetPushRegistration.shared.refresh()
        }
    }

    // MARK: Widget push

    /// Widget push (PROTOCOL.md "Widget push"): the registration reads WidgetKit's token and
    /// the read key here, and the widget extension reads where to fetch from the widget store.
    private func installWidgetPush() {
        let registration = WidgetPushRegistration.shared
        registration.credentials = { [weak self] in
            guard self?.shell?.mockMode != true else { return nil }
            return await Self.widgetPushCredentials(store: .shared)
        }
        registration.registered = { base, deviceID, headers in
            WidgetStore.shared.setPushEndpoint(WidgetPushEndpoint(base: base, device: deviceID, headers: headers))
        }
        registration.registeredBefore = { WidgetStore.shared.pushEndpoint() != nil }
        registration.signedOut = { WidgetStore.shared.clearPush() }
        registration.refresh()
    }

    /// WidgetKit's push token (nil in a build whose extension has no `aps-environment`) and the
    /// read key's hash; the key is made the first time a token exists.
    nonisolated static func widgetPushCredentials(store: WidgetStore) async -> WidgetPushRegistration.Credentials? {
        guard let info = await WidgetCenter.shared.currentPushInfo, !info.token.isEmpty,
              let key = store.pushReadKey(create: true) else { return nil }
        return WidgetPushRegistration.Credentials(token: info.token, readKeyHash: WidgetPushReadKey.hash(key))
    }

    // MARK: Snapshot

    private func watch() {
        withObservationTracking {
            _ = currentSnapshot()
            _ = ChiefSources.shared.mac.isConnected
            _ = ChiefSources.shared.cloud.isConnected
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.refreshAuthor()
                self.writeSoon()
                self.watch()
            }
        }
    }

    /// Lists change in bursts while the link loads; write once they settle.
    private func writeSoon() {
        pendingWrite?.cancel()
        pendingWrite = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            self?.writeNow()
        }
    }

    private func writeNow() {
        pendingWrite?.cancel()
        guard shell != nil else { return }
        if WidgetStore.shared.write(snapshot: currentSnapshot()) {
            AgentWidgetsHost.shared.reloadWidgets()
        }
    }

    func currentSnapshot() -> CmuxWidgetSnapshot {
        guard let shell else { return WidgetStore.shared.snapshot() }
        if shell.mockMode {
            var sample = CmuxWidgetSnapshot.sample()
            sample.answers = WidgetStore.shared.snapshot().answers
            return sample
        }
        return Self.snapshot(store: shell.store, feed: FeedStore.shared.items, chief: ChiefSources.shared.mac)
    }

    static func snapshot(store: AppStore, feed: [FeedItem], chief: ChiefSession?) -> CmuxWidgetSnapshot {
        let macs = store.activeTeam?.macs ?? []
        let macName = Dictionary(macs.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        var agents: [CmuxWidgetSnapshot.Agent] = []
        var workspaces: [CmuxWidgetSnapshot.Workspace] = []
        for workspace in store.workspaces.prefix(60) {
            let mac = macName[workspace.macID] ?? ""
            let agentTabs = workspace.tabs.filter { $0.kind == .agent || $0.agentStatus != nil }
            for tab in agentTabs.prefix(12) {
                let state: String = switch tab.agentStatus {
                case .working?: "running"
                case .waiting?: "waiting"
                case nil: "idle"
                }
                agents.append(.init(
                    id: tab.id, name: tab.title.isEmpty ? (tab.harness ?? "Agent") : tab.title,
                    kind: tab.harness ?? "other", state: state, workspace: workspace.title, mac: mac,
                    lastMessage: tab.subtitle, updatedAt: workspace.lastActivityAt,
                    url: tab.id.hasPrefix("tab_") ? "cmux://tab/\(tab.id)" : nil
                ))
            }
            workspaces.append(.init(
                id: workspace.id, name: workspace.title, mac: mac, branch: workspace.branch,
                unread: workspace.hasUnread ? 1 : 0, agents: agentTabs.count,
                updatedAt: workspace.hasActivityTime ? workspace.lastActivityAt : nil
            ))
        }
        if let chief, let last = chief.lastMessage {
            agents.append(.init(
                id: "chief", name: chief.identity.title, kind: "chief",
                state: chief.isTyping ? "running" : "idle", lastMessage: String(last.text.prefix(160)),
                updatedAt: last.sentAt, url: nil
            ))
        }
        let notifications = feed.filter { !$0.isDone }.prefix(30).map { item in
            let kind: String = switch item.kind {
            case .question, .needsInput: "question"
            case .permission: "permission"
            case .finished: "completed"
            case .failed: "failed"
            case .response: "info"
            }
            return CmuxWidgetSnapshot.Notification(
                id: item.id, title: item.agentName, body: String(item.markdown.prefix(200)), kind: kind,
                at: item.createdAt, url: item.tabID.hasPrefix("tab_") ? "cmux://tab/\(item.tabID)" : nil
            )
        }
        return CmuxWidgetSnapshot(
            takenAt: Date(),
            connected: macs.contains(where: \.isOnline),
            macs: macs.map(\.name),
            workspaces: workspaces,
            agents: agents,
            notifications: Array(notifications)
        )
    }

    // MARK: Asks

    /// Answers the `cmux.ask` prompts widgets made since the app last ran, one at a time.
    func answerPendingAsks() {
        guard !answering, let author = AgentWidgetsHost.shared.author else { return }
        let pending = WidgetStore.shared.pendingAsks()
        guard !pending.isEmpty else { return }
        answering = true
        Task { [weak self] in
            for ask in pending {
                let prompt = "\(ask.prompt)\n\nThis answer is shown in a small Home Screen widget: reply with only the answer, in plain text, no code block."
                if let reply = try? await author.reply(to: prompt) {
                    let text = reply.trimmingCharacters(in: .whitespacesAndNewlines)
                    WidgetStore.shared.record(answer: .init(text: String(text.prefix(600)), at: Date(), agent: author.name), for: ask.prompt)
                }
                WidgetStore.shared.clearAsk(prompt: ask.prompt)
            }
            AgentWidgetsHost.shared.reloadWidgets()
            self?.answering = false
        }
    }
}

/// Chief writes the widget: the request goes to Chief's conversation like any message, and
/// the reply that carries the script comes back to the creation chat.
struct ChiefWidgetAuthor: WidgetAuthor {
    let session: ChiefSession
    let name: String

    func reply(to prompt: String) async throws -> String {
        try await MainActor.run {
            guard session.isConnected else { throw WidgetAuthorUnavailable.agentOffline }
        }
        let before = await MainActor.run { session.lastMessage?.id }
        let sent = await MainActor.run { session.send(text: prompt) }
        guard sent else { throw WidgetAuthorUnavailable.notSent }
        let chiefID = await MainActor.run { session.identity.chiefID }
        let reply = await ObservedWait.until(timeout: .seconds(240)) { @MainActor () -> String? in
            guard let last = session.lastMessage, last.id != before, last.senderID == chiefID, !session.isTyping else { return nil }
            // Chief may say "On it" before the answer; wait for the one with the script or an answer.
            if prompt.contains("```js") && !last.text.contains("render") { return nil }
            return last.text
        }
        guard let reply else { throw WidgetAuthorUnavailable.noAnswer }
        return reply
    }
}

/// Waits for an observable condition without polling: re-checks on each change it reads.
enum ObservedWait {
    @MainActor
    static func until<T: Sendable>(timeout: Duration, _ read: @escaping @MainActor () -> T?) async -> T? {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if let value = read() { return value }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let once = ResumeOnce(continuation)
                withObservationTracking { _ = read() } onChange: { once.resume() }
                Task {
                    try? await Task.sleep(until: deadline, clock: .continuous)
                    once.resume()
                }
            }
        }
        return read()
    }

    private final class ResumeOnce: @unchecked Sendable { // crash-allow: lock-guarded
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Never>?

        init(_ continuation: CheckedContinuation<Void, Never>) {
            self.continuation = continuation
        }

        func resume() {
            let pending = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                defer { continuation = nil }
                return continuation
            }
            pending?.resume()
        }
    }
}

/// Mock mode's author (Settings > Developer > Mock, `CMUX_MOBILE_MOCK_AUTH=1`): answers like an
/// agent would, from the starters, so the creation chat runs with no Mac or Chief.
struct DemoWidgetAuthor: WidgetAuthor {
    var name: String { "Chief" }

    func reply(to prompt: String) async throws -> String {
        try? await Task.sleep(for: .seconds(1.2)) // An agent takes a moment; the demo shows "writing…".
        let request = prompt.components(separatedBy: "The person asked: ").last ?? prompt
        if !prompt.contains("```js") {
            return "Three agents are mid-task: the widget runtime tests on Studio, the proration fix (waiting on your OK for a staging migration), and the docs page. The scrollback bench finished with p50 down 38%."
        }
        let lower = request.lowercased()
        let starter: WidgetStarters.Starter = if lower.contains("score") || lower.contains("win") {
            WidgetStarters.scoreboard
        } else if lower.contains("pr") || lower.contains("pull") || lower.contains("check") {
            WidgetStarters.pullRequests
        } else if lower.contains("waiting") || lower.contains("notif") || lower.contains("need") {
            WidgetStarters.needsYou
        } else if lower.contains("brief") || lower.contains("summar") {
            WidgetStarters.brief
        } else {
            WidgetStarters.agents
        }
        return "\(starter.name)\n\nHere it is: it reads live cmux data at each refresh and handles every size, including the Lock Screen.\n\n```js\n\(starter.source)\n```"
    }
}
#endif
