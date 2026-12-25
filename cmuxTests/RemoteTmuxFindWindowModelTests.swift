import CmuxRemoteSession
import Foundation
import Testing

#if canImport(cmux_DEV)
@testable import cmux_DEV
#elseif canImport(cmux)
@testable import cmux
#endif

/// The find-window panel model: reading pane text host by host, matching as it
/// arrives, and jumping to the chosen result.
@MainActor
@Suite struct RemoteTmuxFindWindowModelTests {
    @Test func contentMatchesFillInAsEachPaneIsRead() async throws {
        let first = RemoteTmuxFindWindowSearchTests.pane(window: 1, name: "editor", order: 0)
        let second = RemoteTmuxFindWindowSearchTests.pane(window: 2, name: "server", order: 1)
        let reads = ReadGate()
        let model = RemoteTmuxFindWindowModel(
            environment: .init(
                candidates: { [first, second] },
                readText: { candidate, _ in await reads.wait(for: candidate.id) },
                jump: { _ in }
            ),
            maximumReadsPerHost: 1
        )

        model.open()
        model.query = "timeout"
        #expect(model.results.isEmpty)
        #expect(model.isReadingHistory)

        // One read at a time on the host, in tab order.
        try await waitUntil { reads.waiting == [first.id] }
        reads.release(first.id, lines: ["timeout in editor"])
        try await waitUntil { model.results.count == 1 }
        #expect(model.results.first?.candidate.id == first.id)
        #expect(model.isReadingHistory)

        try await waitUntil { reads.waiting == [second.id] }
        reads.release(second.id, lines: ["GET /health", "upstream timeout after 30s"])
        try await waitUntil { model.results.count == 2 && !model.isReadingHistory }
        // Content hits list in tab order once both are in.
        #expect(model.results.map(\.candidate.id) == [first.id, second.id])
    }

    @Test func panesOnOneHostAreReadSeveralAtATime() async throws {
        // Each read waits on a round trip to the host, so reading a host's panes one
        // after another took one round trip per pane before the next could start.
        let panes = (0..<3).map {
            RemoteTmuxFindWindowSearchTests.pane(window: $0 + 1, name: "w\($0)", order: $0, host: "alpha")
        }
        let reads = ReadGate()
        let model = RemoteTmuxFindWindowModel(environment: .init(
            candidates: { panes },
            readText: { candidate, _ in await reads.wait(for: candidate.id) },
            jump: { _ in }
        ))

        model.open()
        try await waitUntil { reads.waiting.count == panes.count }
        #expect(Set(reads.waiting) == Set(panes.map(\.id)))
        for pane in panes { reads.release(pane.id, lines: []) }
        try await waitUntil { !model.isReadingHistory }
        model.close()
    }

    @Test(.timeLimit(.minutes(1))) func contentHitsListInTabOrderUpToTheCapWhicheverPaneIsReadFirst() async throws {
        // Twelve panes on twelve hosts, so every read runs at once, each with a full
        // pane's worth of hits. Ten of them fill the cap.
        let perPane = RemoteTmuxFindWindowSearch.maximumContentHitsPerPane
        let panes = (0..<12).map {
            RemoteTmuxFindWindowSearchTests.pane(window: $0 + 1, name: "w\($0)", order: $0, host: "host-\($0)")
        }
        let reads = ReadGate()
        let model = RemoteTmuxFindWindowModel(environment: .init(
            candidates: { panes.reversed() },
            readText: { candidate, _ in await reads.wait(for: candidate.id) },
            jump: { _ in }
        ))
        model.options.matchesWindowNames = false
        model.options.matchesPaneTitles = false
        model.open()
        model.query = "needle"
        try await waitUntil { reads.waiting.count == panes.count }
        let lines = (0..<perPane).map { "needle \($0)" }

        // The sixth pane comes in first; keep its third hit selected.
        reads.release(panes[5].id, lines: lines)
        try await waitUntil { model.results.count == perPane }
        model.moveSelection(by: 2)
        let selected = try #require(model.selectedResult)

        // Panes before it in tab order arrive later and list ahead of it.
        for index in [11, 0, 3, 10, 1, 2, 4, 6, 7, 8, 9] {
            reads.release(panes[index].id, lines: lines)
        }
        try await waitUntil { !model.isReadingHistory && model.results.count == RemoteTmuxFindWindowSearch.maximumContentHits }
        try await waitUntil {
            model.results.map(\.candidate.id) == panes.prefix(10).flatMap { Array(repeating: $0.id, count: perPane) }
        }
        #expect(model.selectedResult?.id == selected.id)
        #expect(model.selectedIndex == 5 * perPane + 2)
        model.close()
    }

    @Test func rowsNameTheirHostOnlyWhenPanesComeFromMoreThanOneServer() {
        let build = RemoteTmuxFindWindowSearchTests.pane(window: 1, name: "work", order: 0, host: "build-host")
        let sameHost = RemoteTmuxFindWindowSearchTests.pane(window: 2, name: "logs", order: 1, host: "build-host")
        let otherHost = RemoteTmuxFindWindowSearchTests.pane(window: 1, name: "work", order: 2, host: "db-host")
        var candidates = [build, sameHost]
        let model = RemoteTmuxFindWindowModel(environment: .init(
            candidates: { candidates },
            readText: { _, _ in nil },
            jump: { _ in }
        ))

        model.open()
        #expect(!model.showsHostLabels)

        // Two "work" sessions with a "work" window, one per host, look alike without it.
        candidates = [build, otherHost]
        model.open()
        #expect(model.showsHostLabels)
        model.close()
    }

    @Test func aPaneReadWithoutItsOldestHistoryIsCountedApartFromUnreadPanes() async throws {
        let cut = RemoteTmuxFindWindowSearchTests.pane(window: 1, name: "long", order: 0)
        let whole = RemoteTmuxFindWindowSearchTests.pane(window: 2, name: "short", order: 1)
        let unreadable = RemoteTmuxFindWindowSearchTests.pane(window: 3, name: "gone", order: 2)
        let model = RemoteTmuxFindWindowModel(environment: .init(
            candidates: { [cut, whole, unreadable] },
            readText: { candidate, _ in
                switch candidate.id {
                case cut.id: return RemoteTmuxPaneText(lines: ["newest"], paneWidth: 80, isTruncated: true)
                case whole.id: return RemoteTmuxPaneText(lines: ["all of it"], paneWidth: 80, isTruncated: false)
                default: return nil
                }
            },
            jump: { _ in }
        ))

        model.open()
        try await waitUntil { !model.isReadingHistory }

        // The panel tells the user some history went unsearched, apart from panes it could not read.
        #expect(model.truncatedPaneCount == 1)
        #expect(model.unreadPaneCount == 1)
        model.close()
    }

    @Test func panesTakeTheirTextFromOneSharedBudget() async throws {
        let first = RemoteTmuxFindWindowSearchTests.pane(window: 1, name: "one", order: 0)
        let second = RemoteTmuxFindWindowSearchTests.pane(window: 2, name: "two", order: 1)
        var remainingAtEachRead: [Int] = []
        let model = RemoteTmuxFindWindowModel(
            environment: .init(
                candidates: { [first, second] },
                readText: { _, budget in
                    remainingAtEachRead.append(budget.remaining)
                    let line = String(repeating: "x", count: 80)
                    guard budget.take(line.utf8.count) else { return nil }
                    return RemoteTmuxPaneText(lines: [line], paneWidth: 80, isTruncated: false)
                },
                jump: { _ in }
            ),
            maximumTextBytes: 100
        )

        model.open()
        try await waitUntil { !model.isReadingHistory }

        // The second pane sees what the first left, and cannot take 80 more.
        #expect(remainingAtEachRead == [100, 20])
        model.close()
    }

    @Test func returnJumpsToTheSelectedResultAndStopsReading() async throws {
        let first = RemoteTmuxFindWindowSearchTests.pane(window: 1, name: "build", order: 0)
        let second = RemoteTmuxFindWindowSearchTests.pane(window: 2, name: "builder", order: 1)
        let third = RemoteTmuxFindWindowSearchTests.pane(window: 3, name: "logs", order: 2)
        var jumped: [RemoteTmuxFindWindowResult] = []
        let reads = ReadGate()
        var readsReturned = 0
        let model = RemoteTmuxFindWindowModel(
            environment: .init(
                candidates: { [first, second, third] },
                readText: { candidate, _ in
                    let text = await reads.wait(for: candidate.id)
                    readsReturned += 1
                    return text
                },
                jump: { jumped.append($0) }
            ),
            maximumReadsPerHost: 2
        )

        model.open()
        model.query = "build"
        try await waitUntil { model.results.count == 2 && reads.waiting.count == 2 }
        model.moveSelection(by: 1)
        model.moveSelection(by: 5)

        #expect(model.activateSelection())
        #expect(jumped.map(\.candidate.windowName) == ["builder"])

        // The reads in flight at the jump come back with matches. The model drops them,
        // and the pane still queued is never read.
        let listed = model.results
        reads.release(first.id, lines: ["build failed"])
        reads.release(second.id, lines: ["build passed"])
        // The model handles the returned text in the same main-actor turn that counts it.
        try await waitUntil { readsReturned == 2 }
        for _ in 0..<20 { await Task.yield() }
        #expect(model.settledPaneCount == 0)
        #expect(reads.waiting.isEmpty)
        #expect(model.results == listed)
    }

    @Test func aPaneListedTwiceIsReadOnce() async throws {
        // A window linked into two mirrored sessions lists its panes once per session.
        let pane = RemoteTmuxFindWindowSearchTests.pane(window: 1, name: "shared", paneId: 42, order: 0)
        let again = RemoteTmuxFindWindowSearchTests.pane(window: 1, name: "shared", paneId: 42, order: 1_000_000)
        var reads = 0
        let model = RemoteTmuxFindWindowModel(environment: .init(
            candidates: { [pane, again] },
            readText: { _, _ in
                reads += 1
                return RemoteTmuxPaneText(lines: ["needle"], paneWidth: 80, isTruncated: false)
            },
            jump: { _ in }
        ))

        model.open()
        model.query = "needle"
        try await waitUntil { !model.isReadingHistory && model.results.count == 1 }
        #expect(reads == 1)
        #expect(model.paneCount == 1)
        model.close()
    }

    @Test func anInvalidRegexIsReportedAndClearsTheResults() async throws {
        let pane = RemoteTmuxFindWindowSearchTests.pane(window: 1, name: "shell", order: 0)
        let model = RemoteTmuxFindWindowModel(environment: .init(
            candidates: { [pane] },
            readText: { _, _ in RemoteTmuxPaneText(lines: ["shell output"], paneWidth: 80, isTruncated: false) },
            jump: { _ in }
        ))
        model.open()
        model.options.syntax = .regex

        model.query = "she(ll"
        #expect(model.queryError != nil)
        #expect(model.results.isEmpty)

        model.query = "she(ll)"
        #expect(model.queryError == nil)
        try await waitUntil { !model.results.isEmpty }
    }

    @Test(.timeLimit(.minutes(1))) func aRegexThatBacktracksOnAWindowNameGivesWayToTheNextKeystroke() async throws {
        // `(a+)+$` against 40 a's and a "!" backtracks for far longer than anyone waits.
        // Matched on the main actor, typing it would hang the app inside the setter below.
        let stuck = RemoteTmuxFindWindowSearchTests.pane(window: 1, name: String(repeating: "a", count: 40) + "!", order: 0)
        let build = RemoteTmuxFindWindowSearchTests.pane(window: 2, name: "build", order: 1)
        let model = RemoteTmuxFindWindowModel(environment: .init(
            candidates: { [stuck, build] },
            readText: { _, _ in nil },
            jump: { _ in }
        ))
        model.open()
        model.options.syntax = .regex

        model.query = "(a+)+$"
        model.query = "build"

        try await waitUntil { model.results.map(\.candidate.windowName) == ["build"] }
        model.close()
    }

    @Test func aRegexKeystrokeKeepsTheSelectionOnAResultThatStillMatches() async throws {
        let first = RemoteTmuxFindWindowSearchTests.pane(window: 1, name: "build", order: 0)
        let second = RemoteTmuxFindWindowSearchTests.pane(window: 2, name: "builder", order: 1)
        let model = RemoteTmuxFindWindowModel(environment: .init(
            candidates: { [first, second] },
            readText: { _, _ in nil },
            jump: { _ in }
        ))
        model.open()
        model.options.syntax = .regex
        model.query = "buil"
        try await waitUntil { model.results.count == 2 }
        model.moveSelection(by: 1)
        #expect(model.selectedResult?.candidate.windowName == "builder")

        // The list empties while the new pattern runs, then the selection returns to "builder".
        model.query = "build"
        try await waitUntil { model.results.count == 2 }
        #expect(model.selectedResult?.candidate.windowName == "builder")
        model.close()
    }

    @Test func theSlotClosesItsModelWhenAnotherOverlayTakesOver() {
        let model = RemoteTmuxFindWindowModel(environment: .init(
            candidates: { [] },
            readText: { _, _ in nil },
            jump: { _ in }
        ))
        var slot = RemoteTmuxFindWindowSlot()
        slot.present(model)
        model.open()
        #expect(slot.activeModel(in: .findTmuxWindow) === model)
        // The palette or the agent inbox opened over find-window must neither render
        // nor route keys to it, before or after the slot hears of the change.
        #expect(slot.activeModel(in: .palette) == nil)
        #expect(slot.activeModel(in: .agentInbox) == nil)

        slot.overlayDidChange(to: .palette)

        #expect(!model.isOpen)
        #expect(slot.activeModel(in: .findTmuxWindow) == nil)
    }

    @Test func presentingAgainClosesTheEarlierModel() {
        let first = RemoteTmuxFindWindowModel(environment: .init(candidates: { [] }, readText: { _, _ in nil }, jump: { _ in }))
        let second = RemoteTmuxFindWindowModel(environment: .init(candidates: { [] }, readText: { _, _ in nil }, jump: { _ in }))
        var slot = RemoteTmuxFindWindowSlot()
        slot.present(first)
        first.open()

        slot.present(second)

        #expect(!first.isOpen)
        #expect(slot.activeModel(in: .findTmuxWindow) === second)
    }

    /// ``waitUntil(_:)`` gave up: the condition did not hold within its deadline.
    private struct ConditionTimedOut: Error {}

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("condition never held")
                throw ConditionTimedOut()
            }
            await Task.yield()
        }
    }
}

/// Holds each pane read until the test releases it.
@MainActor
final class ReadGate {
    private(set) var waiting: [RemoteTmuxFindWindowCandidate.ID] = []
    private var continuations: [RemoteTmuxFindWindowCandidate.ID: CheckedContinuation<RemoteTmuxPaneText?, Never>] = [:]

    func wait(for id: RemoteTmuxFindWindowCandidate.ID) async -> RemoteTmuxPaneText? {
        await withCheckedContinuation { continuation in
            waiting.append(id)
            continuations[id] = continuation
        }
    }

    func release(_ id: RemoteTmuxFindWindowCandidate.ID, lines: [String]) {
        waiting.removeAll { $0 == id }
        continuations.removeValue(forKey: id)?.resume(returning: RemoteTmuxPaneText(lines: lines, paneWidth: 80, isTruncated: false))
    }
}
