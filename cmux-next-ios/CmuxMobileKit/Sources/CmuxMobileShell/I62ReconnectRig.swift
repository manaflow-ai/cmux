#if os(iOS) && DEBUG
import CmuxMobileAgentChat
import CmuxMobileLive
import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import OSLog

private let rigLog = Logger(subsystem: "dev.cmux.mobile", category: "i62-rig")

/// Proof rig for I62 (`-cmux-mobile-demo i62-reconnect`, DEBUG only, never a PR): a Mac whose
/// agents channel drops and comes back, with no person retrying.
///
/// The Mac's acpmux is the stress fleet's mock Codex (``StressCodexMac``: recorded Codex turns,
/// no model, no network). A real ``AcpmuxHub`` binds to it, and the hub's ``AcpmuxHub/onDown``
/// starts the same ``AgentsChannelKeeper`` the live coordinator uses. A drop
/// (`dev.cmux.mobile.rig.i62.drop`, posted by the UI test) closes the channel as a Mac restarting
/// acpmux does; for `outage` after it, a reopened channel is refused (the Mac's agents still
/// starting), then the next reopen binds the mock again.
@MainActor
final class I62ReconnectRig {
    static let shared = I62ReconnectRig()

    let mac = StressCodexMac.recorded(speed: 1.6)
    let hub = AcpmuxHub()
    let keeper = AgentsChannelKeeper()
    let session = StressMockPlan.sessionID(forTab: "\(StressMockPlan.tabPrefix)0") ?? ""
    let outage: Duration = .seconds(5)
    private var downUntil: ContinuousClock.Instant?
    private var channel: StressCodexChannel?
    private var started = false
    /// Each demo tab's started chat: once bound, the tab opens on it.
    var bound: [String: any AgentSessionSource] = [:]

    func start() async {
        guard !started else { return }
        started = true
        await mac.setPlain(true)
        let tab = WorkspaceTab(id: "\(StressMockPlan.tabPrefix)0", kind: .agent, title: "Codex", harness: StressMockPlan.harness)
        await mac.setSessions([Workspace(id: "\(StressMockPlan.prefix)0", macID: "mac-studio", title: "api-server",
                                         directory: "~/Development/api-server", tabs: [tab], lastActivityAt: Date())])
        hub.onDown = { [weak self] in self?.down() }
        RigSignals.observe("i62.drop") { [weak self] in self?.drop() }
        await bindMac()
    }

    /// The Mac restarted acpmux: the channel closes under a link that stays up.
    func drop() {
        rigLog.notice("drop: the channel closes; reopens are refused for 5 s")
        downUntil = ContinuousClock.now + outage
        let closing = channel
        channel = nil
        Task { await closing?.close(code: "eof", reason: "the Mac restarted its agents") }
    }

    private func down() {
        rigLog.notice("hub down: keeper reopens")
        keeper.keep(hub, clock: ContinuousClock(), canTry: { true }, reopen: { [weak self] in await self?.reopen() })
    }

    private func reopen() async {
        if let until = downUntil, ContinuousClock.now < until {
            rigLog.notice("reopen: refused (agents still starting)")
            await hub.bind(Self.refusing())
            return
        }
        downUntil = nil
        rigLog.notice("reopen: binds the Mac")
        await bindMac()
    }

    private func bindMac() async {
        let channel = mac.channel()
        self.channel = channel
        await hub.bind(channel)
        rigLog.notice("bound: ready \(self.hub.isReady, privacy: .public)")
    }

    /// A Mac whose agents are still starting: every request is refused.
    private static func refusing() -> any LinkChannel {
        RefusingChannel()
    }
}

/// An acpmux channel that answers every request with an error, as a Mac's agents still starting.
private final class RefusingChannel: LinkChannel, @unchecked Sendable {
    let id: UInt32 = 3
    private let stream: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private var iterator: AsyncStream<Data>.AsyncIterator

    init() {
        (stream, continuation) = AsyncStream.makeStream()
        iterator = stream.makeAsyncIterator()
    }

    func send(_ data: Data) async throws {
        for line in data.split(separator: 0x0A) {
            guard let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  let id = object["id"] else { continue }
            let reply: [String: Any] = ["jsonrpc": "2.0", "id": id,
                                        "error": ["code": -32000, "message": "agents are starting"]]
            if let data = try? JSONSerialization.data(withJSONObject: reply) { continuation.yield(data) }
        }
    }

    func receive() async throws -> Data? { await iterator.next() }

    func close(code: String, reason: String) async { continuation.finish() }
}

extension DemoDriver {
    /// I62: a new agent tab whose first message goes out while the Mac's agents channel is down;
    /// the channel comes back on its own and the mock Codex answers (I62AgentsReconnectUITests).
    func i62Reconnect() async {
        let rig = I62ReconnectRig.shared
        await rig.start()
        // The tab is a Codex chat, as the mock Mac's agent is.
        if let w = shell.store.workspaces.firstIndex(where: { $0.id == "ws-cmux" }),
           let t = shell.store.workspaces[w].tabs.firstIndex(where: { $0.id == "t-claude" }) {
            shell.store.workspaces[w].tabs[t].harness = StressMockPlan.harness
            shell.store.workspaces[w].tabs[t].title = "Codex"
        }
        AgentSessionDirectory.shared.makeSource = { summary in
            var summary = summary
            summary.status = .idle
            if let source = rig.bound[summary.id] { return source }
            let tab = summary.id
            let hooks = StartOnSendAgentSource.Hooks(
                start: { _ in
                    // The Mac's daemon starts the chat (no agents channel needed: I62).
                    try await Task.sleep(for: .milliseconds(600))
                    // As the live start (`startAppTab`) does: the phone started this session.
                    rig.hub.noteStartedHere(rig.session)
                    return .bound(session: rig.session)
                },
                sessionSource: { session in
                    let source = rig.hub.source(sessionID: session, summary: summary)
                    rig.bound[tab] = source
                    Task { @MainActor in AgentSessionDirectory.shared.invalidate(id: summary.id, macID: summary.macID) }
                    return source
                },
                waitForMac: { true })
            return StartOnSendAgentSource(summary: summary, macName: "MacBook Pro", supported: true, hooks: hooks)
        }
        shell.tab = .home
        shell.homePath.append(AgentChatDestination(workspaceID: "ws-cmux", tabID: "t-claude"))
    }
}
#endif
