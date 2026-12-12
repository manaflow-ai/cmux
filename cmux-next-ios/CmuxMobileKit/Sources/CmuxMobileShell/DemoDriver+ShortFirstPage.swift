#if os(iOS) && DEBUG
import CmuxMobileAgentChat
import Foundation

/// `-cmux-mobile-demo short-first-page-chat`: a chat that opens on one short turn with older
/// history on its Mac, whose page comes `CMUX_MOBILE_EARLIER_DELAY` seconds (default 3) after the
/// list asks for it (Aziz, 2026-12-06: such a page landed as he scrolled the short list and moved
/// what he was reading; ChatOlderPageTouchUITests holds a finger on the list while it lands).
extension DemoDriver {
    func shortFirstPageChat() {
        let delay = Double(ProcessInfo.processInfo.environment["CMUX_MOBILE_EARLIER_DELAY"] ?? "") ?? 3
        AgentSessionDirectory.shared.makeSource = { summary in
            var summary = summary
            summary.status = .idle
            return ShortFirstPageSource(summary: summary, delay: .seconds(delay))
        }
        shell.tab = .chief
        shell.chiefPath.append(AgentChatDestination(workspaceID: "ws-cmux", tabID: "t-claude"))
    }
}

/// One short turn at open; the older page (a long answer and the turns before it) on the first ask, late.
@MainActor
final class ShortFirstPageSource: AgentSessionSource {
    let summary: AgentSessionSummary
    private let delay: Duration
    private var continuations: [AsyncStream<AgentSessionEvent>.Continuation] = []
    private var asked = false
    static let newestAnswer = "Newest answer: the list ran with 500 rows."

    init(summary: AgentSessionSummary, delay: Duration) {
        self.summary = summary
        self.delay = delay
    }

    private static let base = Date(timeIntervalSince1970: 1_796_600_000)

    private static func turn(_ id: String, _ prompt: String, _ answer: String, minute: Double) -> [AgentSessionEvent] {
        let at = base.addingTimeInterval(minute * 60)
        return [.userMessage(text: prompt, promptId: "p-\(id)", turnId: id, attachments: [], at: at),
                .turnStarted(turnId: id, at: at),
                .update(.agentMessageChunk(text: answer, messageId: "\(id)-m")),
                .turnResult(turnId: id, status: .completed, errorText: nil, at: at.addingTimeInterval(3))]
    }

    func events() -> AsyncStream<AgentSessionEvent> {
        let (stream, continuation) = AsyncStream<AgentSessionEvent>.makeStream(bufferingPolicy: .unbounded)
        continuation.yield(.batch([.earlierHistory(true)] + Self.turn("newest", "vgg", Self.newestAnswer, minute: 100)))
        continuations.append(continuation)
        return stream
    }

    func loadEarlierHistory() {
        guard !asked else {
            for continuation in continuations { continuation.yield(.earlierPage([], hasEarlier: false)) }
            return
        }
        asked = true
        let delay = delay
        Task { @MainActor [weak self] in
            // Demo only: stands in for a Mac whose page of a long answer takes seconds to read.
            try? await Task.sleep(for: delay)
            guard let self else { return }
            var page: [AgentSessionEvent] = []
            for index in 0..<12 {
                page += Self.turn("old-\(index)", "Question \(index): what does step \(index) do?",
                                  "Step \(index) reads the frame header, checks its length against the window and hands the body to the dialer.",
                                  minute: Double(index))
            }
            let paragraphs = (0..<60).map { "Part \($0) of the design: the link keeps its frames in order, counts what it sent and reads again from the last one it saw after a reconnect." }
            page += Self.turn("long", "Write the whole design down, every part of it.", paragraphs.joined(separator: "\n\n"), minute: 50)
            for continuation in self.continuations { continuation.yield(.earlierPage(page, hasEarlier: false)) }
        }
    }

    func send(_ intent: AgentClientIntent) {}
}
#endif
