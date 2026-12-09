import CmuxRemoteSession
import Foundation
import Testing

#if canImport(cmux_DEV)
@testable import cmux_DEV
#elseif canImport(cmux)
@testable import cmux
#endif

/// Reading a pane's whole tmux history as plain text for find-window, in bounded
/// chunks that each wait for the previous reply.
@MainActor
@Suite struct RemoteTmuxPaneTextReaderTests {
    @Test func historyIsReadNewestFirstOneChunkAtATime() async throws {
        let far = ScriptedTmux(replies: [
            "display-message": .lines(["2500 200 0"]),
            "capture-pane -p -J -S -4000 -E -2001": .lines(["old-1", "old-2"]),
            "capture-pane -p -J -S -2000 -E -1": .lines(["recent"]),
            "capture-pane -p -J -t": .lines(["$ grep needle", "", "  "]),
        ])
        let reader = RemoteTmuxPaneTextReader(query: far.query)

        let text = try #require(await reader.read(paneId: 7, budget: Self.unbounded))

        // The history size and the screen go out together; see
        // theScreenAndTheHistorySizeAreAskedForTogether.
        #expect(Set(far.commands.prefix(2)) == [
            "display-message -p -t %7 -F \"#{history_size} #{pane_width} #{alternate_on}\"",
            "capture-pane -p -J -t %7",
        ])
        #expect(Array(far.commands.dropFirst(2)) == [
            "capture-pane -p -J -S -2000 -E -1 -t %7",
            "capture-pane -p -J -S -4000 -E -2001 -t %7",
            // How much history tmux holds once the oldest chunk is read.
            "display-message -p -t %7 -F \"#{history_size} #{pane_width} #{alternate_on}\"",
        ])
        // After the first two, every command waits for the reply before it.
        #expect(far.inFlightAtSend.dropFirst(2).allSatisfy { $0 == 1 })
        // Blank rows under the prompt are dropped so the bottom line is real text.
        #expect(text.lines == ["old-1", "old-2", "recent", "$ grep needle"])
        #expect(text.screenLineCount == 1)
        #expect(!text.isTruncated)
    }

    @Test func theScreenAndTheHistorySizeAreAskedForTogether() async throws {
        // Neither needs the other's reply, so a pane without history costs one round trip.
        let held = HeldTmux()
        let reader = RemoteTmuxPaneTextReader(query: held.query)

        let read = Task { await reader.read(paneId: 4, budget: Self.unbounded) }
        try await waitUntil { held.pending.count == 2 }
        #expect(Set(held.pending.map(\.command)) == [
            "display-message -p -t %4 -F \"#{history_size} #{pane_width} #{alternate_on}\"",
            "capture-pane -p -J -t %4",
        ])
        // Answer whatever is asked from here on, so a reader that asks one at a time still ends.
        let answering = Task { @MainActor in
            while !Task.isCancelled {
                held.answerAll { $0.hasPrefix("display-message") ? .lines(["0 80 0"]) : .lines(["$ prompt"]) }
                await Task.yield()
            }
        }
        defer { answering.cancel() }

        let text = try #require(await read.value)
        #expect(text.lines == ["$ prompt"])
    }

    @Test func aFullScreenAppIsReadFromItsScreenOnly() async throws {
        let far = ScriptedTmux(replies: [
            "display-message": .lines(["0 120 1"]),
            "capture-pane -p -J -t": .lines(["vim buffer"]),
        ])
        let reader = RemoteTmuxPaneTextReader(query: far.query)

        let text = try #require(await reader.read(paneId: 3, budget: Self.unbounded))

        #expect(far.commands.count == 2)
        #expect(text.lines == ["vim buffer"])
    }

    @Test func aFailedChunkGivesUpOnThePane() async {
        let far = ScriptedTmux(replies: [
            "display-message": .lines(["100 80 0"]),
            "capture-pane -p -J -t": .lines(["$ "]),
            "capture-pane -p -J -S": .unanswered,
        ])
        let reader = RemoteTmuxPaneTextReader(query: far.query)

        #expect(await reader.read(paneId: 3, budget: Self.unbounded) == nil)
        #expect(far.commands.count == 3)
    }

    @Test func historyPastTheByteBudgetKeepsTheScreenAndNewestRows() async throws {
        // 3,000 rows at 200 columns read as two chunks. The budget holds the screen
        // (8 bytes) and the newest chunk (16 bytes) but not the oldest (10 bytes).
        let far = ScriptedTmux(replies: [
            "display-message": .lines(["3000 200 0"]),
            "capture-pane -p -J -S -4000 -E -2001": .lines(["old-1", "old-2"]),
            "capture-pane -p -J -S -2000 -E -1": .lines(["recent-1", "recent-2"]),
            "capture-pane -p -J -t": .lines(["$ prompt"]),
        ])
        let budget = RemoteTmuxFindWindowTextBudget(bytes: 30)

        let text = try #require(await RemoteTmuxPaneTextReader(query: far.query).read(paneId: 7, budget: budget))

        #expect(text.lines == ["recent-1", "recent-2", "$ prompt"])
        #expect(text.isTruncated)
        #expect(budget.remaining == 6)
    }

    @Test func aScreenOverTheBudgetReadsNothingMore() async throws {
        let far = ScriptedTmux(replies: [
            "display-message": .lines(["3000 200 0"]),
            "capture-pane -p -J -t": .lines(["a screen longer than the budget"]),
            "capture-pane -p -J -S": .lines(["history"]),
        ])
        let budget = RemoteTmuxFindWindowTextBudget(bytes: 4)

        #expect(await RemoteTmuxPaneTextReader(query: far.query).read(paneId: 7, budget: budget) == nil)
        #expect(far.commands.count == 2)
        #expect(budget.remaining == 4)
    }

    @Test func aPaneThatFailsMidReadGivesItsBytesBack() async throws {
        // The screen takes 80 of 100 bytes, then the history chunk gets no reply.
        let failing = ScriptedTmux(replies: [
            "display-message": .lines(["100 80 0"]),
            "capture-pane -p -J -t": .lines([String(repeating: "x", count: 80)]),
            "capture-pane -p -J -S": .unanswered,
        ])
        let budget = RemoteTmuxFindWindowTextBudget(bytes: 100)

        #expect(await RemoteTmuxPaneTextReader(query: failing.query).read(paneId: 3, budget: budget) == nil)

        // The pane kept no text, so the next pane can use the whole budget.
        #expect(budget.remaining == 100)
        let next = ScriptedTmux(replies: [
            "display-message": .lines(["0 80 0"]),
            "capture-pane -p -J -t": .lines([String(repeating: "y", count: 30)]),
        ])
        let text = try #require(await RemoteTmuxPaneTextReader(query: next.query).read(paneId: 4, budget: budget))
        #expect(text.lines.first?.count == 30)
    }

    @Test func aReadCancelledMidPaneGivesItsBytesBack() async throws {
        let budget = RemoteTmuxFindWindowTextBudget(bytes: 100)
        let script = ScriptedTmux(replies: [
            "display-message": .lines(["3000 80 0"]),
            "capture-pane -p -J -t": .lines(["screen"]),
            "capture-pane -p -J -S": .lines(["history"]),
        ])
        // The panel closes while the first history chunk is in flight.
        let reader = RemoteTmuxPaneTextReader(query: { command in
            if command.contains(" -S ") { withUnsafeCurrentTask { $0?.cancel() } }
            return await script.query(command)
        })

        let read = Task { await reader.read(paneId: 3, budget: budget) }

        #expect(await read.value == nil)
        #expect(budget.remaining == 100)
    }

    @Test func aScreenOnlyReadCancelledDuringItsScreenGivesItsBytesBack() async throws {
        // A full-screen app has no history, so the screen is the read's only capture.
        let budget = RemoteTmuxFindWindowTextBudget(bytes: 100)
        let script = ScriptedTmux(replies: [
            "display-message": .lines(["0 80 1"]),
            "capture-pane -p -J -t": .lines(["vim buffer"]),
        ])
        // The panel closes while the screen capture is in flight.
        let reading = ReadHandle()
        let reader = RemoteTmuxPaneTextReader(query: { command in
            if command.hasPrefix("capture-pane") { reading.task?.cancel() }
            return await script.query(command)
        })

        let read = Task { await reader.read(paneId: 3, budget: budget) }
        reading.task = read

        #expect(await read.value == nil)
        #expect(budget.remaining == 100)
    }

    @Test func aReadCancelledDuringItsLastHistoryChunkGivesItsBytesBack() async throws {
        // 100 rows at 80 columns read as one chunk, so cancelling during it leaves no
        // later chunk to notice.
        let budget = RemoteTmuxFindWindowTextBudget(bytes: 100)
        let script = ScriptedTmux(replies: [
            "display-message": .lines(["100 80 0"]),
            "capture-pane -p -J -t": .lines(["screen"]),
            "capture-pane -p -J -S": .lines(["history"]),
        ])
        let reader = RemoteTmuxPaneTextReader(query: { command in
            if command.contains(" -S ") { withUnsafeCurrentTask { $0?.cancel() } }
            return await script.query(command)
        })

        let read = Task { await reader.read(paneId: 3, budget: budget) }

        #expect(await read.value == nil)
        #expect(budget.remaining == 100)
        #expect(script.commands.filter { $0.contains(" -S ") }.count == 1)
    }

    @Test(arguments: [(5_000, true), (4_000, false), (2_600, false)])
    func historyThatGrewPastTheOldestChunkMarksTheTextTruncated(historyAfter: Int, truncated: Bool) async throws {
        // Planned at 2,500 rows on a 200-column pane, the oldest chunk reads -4000...-2001.
        // By the time it is read, tmux may hold more history than that chunk reaches.
        var shapes = ["2500 200 0", "\(historyAfter) 200 0"]
        let script = ScriptedTmux(replies: [
            "capture-pane -p -J -t": .lines(["$ prompt"]),
            "capture-pane -p -J -S": .lines(["history"]),
        ])
        let reader = RemoteTmuxPaneTextReader(query: { command in
            if command.hasPrefix("display-message") {
                return .lines([shapes.count > 1 ? shapes.removeFirst() : shapes[0]])
            }
            return await script.query(command)
        })

        let text = try #require(await reader.read(paneId: 7, budget: Self.unbounded))

        #expect(script.commands.contains("capture-pane -p -J -S -4000 -E -2001 -t %7"))
        #expect(text.isTruncated == truncated)
    }

    @Test func historyThatGrewPastAPlanWithNoGrowthRoomMarksTheTextTruncated() async throws {
        // At 12,000 columns a plain-text chunk holds 43 rows, so 88,064 rows fill all 2,048
        // chunks and the oldest one has no room for rows that scroll in late.
        var shapes = ["88064 12000 0", "88065 12000 0"]
        let script = ScriptedTmux(replies: [
            "capture-pane -p -J -t": .lines(["$ prompt"]),
            "capture-pane -p -J -S": .lines(["history"]),
        ])
        let reader = RemoteTmuxPaneTextReader(query: { command in
            if command.hasPrefix("display-message") {
                return .lines([shapes.count > 1 ? shapes.removeFirst() : shapes[0]])
            }
            return await script.query(command)
        })

        let text = try #require(await reader.read(paneId: 7, budget: Self.unbounded))

        #expect(script.commands.contains("capture-pane -p -J -S -88064 -E -88022 -t %7"))
        #expect(text.isTruncated)
    }

    @Test(arguments: ["unanswered", "error", "empty", "malformed"])
    func historyWhoseSizeCannotBeReadAgainMarksTheTextTruncated(reply: String) async throws {
        // Without the history size after the oldest chunk, nothing says older rows were read.
        let again: RemoteTmuxRawQueryOutcome = switch reply {
        case "unanswered": .unanswered
        case "error": .error(["can't find pane: %7"])
        case "empty": .lines([])
        default: .lines(["not a shape"])
        }
        var shapes: [RemoteTmuxRawQueryOutcome] = [.lines(["2500 200 0"]), again]
        let script = ScriptedTmux(replies: [
            "capture-pane -p -J -t": .lines(["$ prompt"]),
            "capture-pane -p -J -S": .lines(["history"]),
        ])
        let reader = RemoteTmuxPaneTextReader(query: { command in
            if command.hasPrefix("display-message") { return shapes.removeFirst() }
            return await script.query(command)
        })

        let text = try #require(await reader.read(paneId: 7, budget: Self.unbounded))

        #expect(text.lines == ["history", "history", "$ prompt"])
        #expect(text.isTruncated)
    }

    @Test func historyPastTheCapIsMarkedTruncated() async throws {
        let far = ScriptedTmux(replies: [
            "display-message": .lines(["900 80 0"]),
            "capture-pane": .lines(["row"]),
        ])
        var reader = RemoteTmuxPaneTextReader(query: far.query)
        reader.maximumRows = 100

        let text = try #require(await reader.read(paneId: 3, budget: Self.unbounded))

        #expect(text.isTruncated)
        #expect(far.commands[2] == "capture-pane -p -J -S -100 -E -1 -t %3")
    }
}

extension RemoteTmuxPaneTextReaderTests {
    static var unbounded: RemoteTmuxFindWindowTextBudget { RemoteTmuxFindWindowTextBudget(bytes: .max) }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("condition never held")
                return
            }
            await Task.yield()
        }
    }
}

/// The read under test, so a scripted reply can cancel it the way closing the panel does.
@MainActor
final class ReadHandle {
    var task: Task<RemoteTmuxPaneText?, Never>?
}

/// Holds every command until the test answers it, to show which are in flight together.
@MainActor
final class HeldTmux {
    private(set) var pending: [(command: String, continuation: CheckedContinuation<RemoteTmuxRawQueryOutcome, Never>)] = []

    var query: @MainActor (String) async -> RemoteTmuxRawQueryOutcome {
        { [self] command in
            await withCheckedContinuation { pending.append((command, $0)) }
        }
    }

    func answerAll(_ reply: (String) -> RemoteTmuxRawQueryOutcome) {
        let answering = pending
        pending = []
        for (command, continuation) in answering { continuation.resume(returning: reply(command)) }
    }
}

/// A far end that answers by command prefix and records what it was asked.
@MainActor
final class ScriptedTmux {
    private let replies: [(prefix: String, reply: RemoteTmuxRawQueryOutcome)]
    private(set) var commands: [String] = []
    private(set) var mostInFlight = 0
    /// Commands in flight as each command was sent, itself included.
    private(set) var inFlightAtSend: [Int] = []
    private var inFlight = 0

    init(replies: KeyValuePairs<String, RemoteTmuxRawQueryOutcome>) {
        self.replies = replies.map { ($0.key, $0.value) }
    }

    var query: @MainActor (String) async -> RemoteTmuxRawQueryOutcome {
        { [self] command in
            commands.append(command)
            inFlight += 1
            inFlightAtSend.append(inFlight)
            mostInFlight = max(mostInFlight, inFlight)
            await Task.yield()
            inFlight -= 1
            // Longest matching prefix wins, so a specific chunk beats "capture-pane".
            return replies
                .filter { command.hasPrefix($0.prefix) }
                .max { $0.prefix.count < $1.prefix.count }?
                .reply ?? .unanswered
        }
    }
}
