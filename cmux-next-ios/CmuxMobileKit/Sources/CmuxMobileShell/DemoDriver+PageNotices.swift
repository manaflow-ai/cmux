#if os(iOS) && DEBUG
import CmuxMobileAgentChat
import CmuxMobileDesign
import CmuxMobileTerminal
import Foundation

/// `-cmux-mobile-demo page-notice-*`: a workspace tab whose page has something to say, which the
/// workspace's top toast says, never its dock (ComposerNoticesToastUITests; Aziz, 2026-12-04: "no
/// reconnecting or mini-notifications should appear here in the composer bar, move everything to
/// the top overlaying toast"). Each holds its notice, then the link comes back and it goes:
/// - `page-notice-terminal`: the zsh tab reattaching past the link's grace ("Reconnecting to Demo
///   Mac… · Retry"); Retry attaches it, as does `CMUX_MOBILE_DEMO_RECONNECT_SECONDS` after the line;
/// - `page-notice-terminal-offline`: the same tab with its Mac offline ("Demo Mac is offline ·
///   Retry", no spinner);
/// - `page-notice-agent`: the Claude tab with a turn, its Mac lost 1 s in ("Connecting to Demo
///   Mac… · Retry" past the link's grace), back on Retry or `CMUX_MOBILE_DEMO_RECONNECT_SECONDS`
///   (default 20) after;
/// - `page-notice-agent-error`: the Claude tab's send not sent, in the app's words
///   (``AgentChatStore/unreachableNotSentReason(macName:seconds:)``), until it is dismissed.
///
/// The connection lines wait the link's grace (``LinkNoticeGrace/delay``, 3.5 s) from the drop. With
/// `CMUX_MOBILE_DEMO_DROP_AT` (seconds since 1970) the link drops at that instant, not as soon as the
/// page shows, so a UI test on the same Mac times the grace from it (``dropAt``).
/// Only what the tree before the move had, so the same test shows the bad state there.
extension DemoDriver {
    nonisolated static let pageNoticeNames: Set<String> = [
        "page-notice-terminal", "page-notice-terminal-offline", "page-notice-agent", "page-notice-agent-error",
    ]

    /// When the scene's link drops (`CMUX_MOBILE_DEMO_DROP_AT`): the wall clock the simulator shares
    /// with the UI test runner. Nil: as soon as the page shows.
    nonisolated static var dropAt: Date? {
        ProcessInfo.processInfo.environment["CMUX_MOBILE_DEMO_DROP_AT"].flatMap(Double.init)
            .map { Date(timeIntervalSince1970: $0) }
    }

    /// Waits until ``dropAt`` (demo pacing on the shared wall clock, not synchronization). With a
    /// tight tolerance: a sleep's default leeway is a tenth of it, so a 20 s wait could drop the
    /// link 2 s late and skew what the test times.
    func waitForDrop() async {
        guard let at = Self.dropAt else { return }
        let wait = at.timeIntervalSinceNow
        if wait > 0 { try? await Task.sleep(for: .seconds(wait), tolerance: .milliseconds(10)) }
    }

    func pageNotice(_ name: String) async {
        let terminal = name.hasPrefix("page-notice-terminal")
        let tabID = terminal ? "t-zsh" : "t-claude"
        let back = ProcessInfo.processInfo.environment["CMUX_MOBILE_DEMO_RECONNECT_SECONDS"].flatMap(Double.init)
        if name == "page-notice-agent" {
            AgentSessionDirectory.shared.makeSource = { summary in
                var summary = summary
                summary.macName = "Demo Mac"
                let source = DroppingAgentSource(summary: summary, downAfter: 1, downAt: Self.dropAt, backAfter: back ?? 20)
                // The toast's Retry, as the live link's redial: the Mac comes back.
                AgentSessionDirectory.shared.reconnect = { [weak source] _ in source?.comeBack() }
                return source
            }
        }
        shell.store.requestOpen(tabID: tabID, in: "ws-cmux")
        shell.tab = .workspaces
        await pause(1.0)
        guard let workspace = shell.store.workspace(id: "ws-cmux") else { return }
        shell.workspacesPath = [workspace]
        await pause(1.5)
        switch name {
        case "page-notice-terminal", "page-notice-terminal-offline":
            guard let model = shell.terminalTabs.model(forTabID: tabID) else { return }
            await waitForDrop()
            model.demoConnection(name.hasSuffix("offline") ? .offline(mac: "Demo Mac") : .reattaching(mac: "Demo Mac"))
            model.reconnect = { [weak model] in model?.demoConnection(.attached) }
            guard let back else { return }
            // The line shows after the link's grace; it stays `back` seconds, then the link is back.
            let grace = LinkNoticeGrace.delay.components
            await pause(Double(grace.seconds) + Double(grace.attoseconds) / 1e18 + back)
            model.demoConnection(.attached)
        case "page-notice-agent-error":
            guard let store = AgentSessionDirectory.shared.existingStore(id: tabID, macID: workspace.macID) else { return }
            store.clientError = AgentChatStore.unreachableNotSentReason(macName: "Demo Mac", seconds: 10)
        default:
            break
        }
    }
}

/// A chat with one finished turn whose Mac drops `downAfter` seconds in (at `downAt` when given)
/// and comes back `backAfter` seconds later (demo pacing, not synchronization), or at once on Retry
/// (``comeBack()``). Sends while away come back.
@MainActor
final class DroppingAgentSource: AgentSessionSource {
    let summary: AgentSessionSummary
    private let downAfter: Double
    private let downAt: Date?
    private let backAfter: Double
    private var continuations: [AsyncStream<AgentSessionEvent>.Continuation] = []

    init(summary: AgentSessionSummary, downAfter: Double, downAt: Date? = nil, backAfter: Double) {
        self.summary = summary
        self.downAfter = downAfter
        self.downAt = downAt
        self.backAfter = backAfter
    }

    func events() -> AsyncStream<AgentSessionEvent> {
        let (stream, continuation) = AsyncStream<AgentSessionEvent>.makeStream()
        continuations.append(continuation)
        let now = Date()
        continuation.yield(.batch([
            .userMessage(text: "Why does the second build step fail?", promptId: "p1", turnId: "t1", attachments: [], at: now),
            .turnResult(turnId: "t1", status: .completed, errorText: nil, at: now),
        ]))
        continuation.yield(.status(.idle))
        let down = downAt.map { max(0, $0.timeIntervalSinceNow) } ?? downAfter
        let back = backAfter
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(down), tolerance: .milliseconds(10)) // at `downAt`, not seconds after
            continuation.yield(.status(.disconnected))
            try? await Task.sleep(for: .seconds(back))
            continuation.yield(.status(.idle))
        }
        return stream
    }

    /// The Mac is back (the toast's Retry, as the live link's redial).
    func comeBack() {
        for continuation in continuations { continuation.yield(.status(.idle)) }
    }

    func send(_ intent: AgentClientIntent) {
        guard case .prompt(let text, let attachments, _, let promptID, _) = intent else { return }
        for continuation in continuations {
            continuation.yield(.promptNotSent(text: text, attachments: attachments, promptID: promptID,
                                              reason: AgentChatStore.unreachableNotSentReason(macName: "Demo Mac", seconds: 10)))
        }
    }
}
#endif
