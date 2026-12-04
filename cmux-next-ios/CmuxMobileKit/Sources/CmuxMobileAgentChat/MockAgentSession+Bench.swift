// DEBUG and Demo builds only: the chat engines bench's mock transcript (ChatBenchFixture).
#if DEBUG
import Foundation

extension MockAgentSession {
    /// The bench's history: the newest page of the long transcript, with older pages to read
    /// (``loadEarlierHistory()``), as a Mac serves a long chat.
    func replayBenchHistory() {
        let settings = ChatBenchSettings.shared
        let total = settings.turns
        let start = max(0, total - settings.pageTurns)
        benchOldestTurn = start
        emit(.update(.sessionInfo(title: "Bench: \(settings.messages) messages")))
        for event in ChatBenchFixture.turns(start..<total) { emit(event) }
        emit(.earlierHistory(start > 0))
    }

    /// The page before the oldest turn sent, after the Mac's read time (or when the bench
    /// recorder releases it).
    public func loadEarlierHistory() {
        guard ChatBenchSettings.shared.enabled, let end = benchOldestTurn, end > 0 else { return }
        let settings = ChatBenchSettings.shared
        let start = max(0, end - settings.pageTurns)
        benchOldestTurn = start
        let events = ChatBenchFixture.turns(start..<end)
        ChatBenchFixture.request(after: settings.pageDelay) { [weak self] in
            self?.emit(.earlierPage(events, hasEarlier: start > 0))
        }
    }

    /// The bench's streamed turn (``ChatBenchFixture/streamSteps(turn:)``) at
    /// `CMUX_MOBILE_CHAT_BENCH_TPS` tokens a second, a token being one four-character chunk.
    func benchStream(turnID: String) async throws {
        let chunkSize = 4
        let delay = Duration.seconds(1 / ChatBenchSettings.shared.tokensPerSecond)
        for step in ChatBenchFixture.streamSteps(turn: turnID) {
            switch step {
            case .text(let text, let segment):
                var index = text.startIndex
                while index < text.endIndex {
                    let end = text.index(index, offsetBy: chunkSize, limitedBy: text.endIndex) ?? text.endIndex
                    emit(.update(.agentMessageChunk(text: String(text[index..<end]), messageId: "\(turnID)-bench-m\(segment)")))
                    index = end
                    try await sleep(delay)
                    try Task.checkCancellation()
                }
            case .toolOpens(let call):
                emit(.update(.toolCall(call)))
            case .toolCloses(let update):
                emit(.update(.toolCallUpdate(update)))
            case .pause(let duration):
                try await sleep(duration)
                try Task.checkCancellation()
            }
        }
    }
}
#endif
