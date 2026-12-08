import CmuxRemoteSession
import Foundation
import Testing

#if canImport(cmux_DEV)
@testable import cmux_DEV
#elseif canImport(cmux)
@testable import cmux
#endif

/// The order find-window reads a host's panes in, and the pane text it keeps from one
/// opening to the next.
@MainActor
@Suite struct RemoteTmuxFindWindowTextCacheTests {
    @Test func listPanesRowsParseByPaneId() {
        let panes = RemoteTmuxPaneActivity.byPane([
            "%12 300 200 50 0 1765000000",
            // The same window linked into a second session lists its panes again.
            "%12 300 200 50 0 1765000000",
            "%7 0 80 24 1 1765000100",
            "not a row",
            "%9 -1 80 24 0 1765000000",
            "%10 5 80 24 2 1765000000",
        ])

        #expect(panes.count == 2)
        #expect(panes[12] == RemoteTmuxPaneActivity(
            historySize: 300, paneWidth: 200, paneHeight: 50, isAlternateScreen: false, windowActivity: 1_765_000_000
        ))
        #expect(panes[7]?.isAlternateScreen == true)
    }

    @Test func theFocusedWorkspaceIsReadFirstThenTheMostRecentlyActive() async throws {
        let quiet = Self.pane(window: 1, name: "quiet", order: 0)
        let busy = Self.pane(window: 2, name: "busy", order: 1)
        let here = Self.pane(window: 3, name: "here", order: 2, focused: true)
        let unknown = Self.pane(window: 4, name: "unknown", order: 3)
        let activity = [
            quiet.paneId: Self.activity(at: 100),
            busy.paneId: Self.activity(at: 300),
            here.paneId: Self.activity(at: 200),
        ]
        let reads = ReadGate()
        let model = RemoteTmuxFindWindowModel(
            environment: .init(
                candidates: { [quiet, busy, here, unknown] },
                readText: { candidate, _ in await reads.wait(for: candidate.id) },
                jump: { _ in },
                paneActivity: { _ in activity }
            ),
            maximumReadsPerHost: 1
        )

        model.open()
        for expected in [here, busy, quiet, unknown] {
            try await waitUntil { reads.waiting == [expected.id] }
            reads.release(expected.id, lines: [])
        }
        try await waitUntil { !model.isReadingHistory }
        model.close()
    }

    @Test func anUnchangedPaneIsSearchedFromKeptTextAndAChangedOneIsReadAgain() async throws {
        let still = Self.pane(window: 1, name: "still", order: 0)
        let moving = Self.pane(window: 2, name: "moving", order: 1)
        var activity = [still.paneId: Self.activity(at: 100), moving.paneId: Self.activity(at: 100)]
        let cache = RemoteTmuxFindWindowTextCache()
        let reads = ReadGate()
        var readCount: [RemoteTmuxFindWindowCandidate.ID: Int] = [:]
        func makeModel() -> RemoteTmuxFindWindowModel {
            RemoteTmuxFindWindowModel(
                environment: .init(
                    candidates: { [still, moving] },
                    readText: { candidate, _ in
                        readCount[candidate.id, default: 0] += 1
                        return await reads.wait(for: candidate.id)
                    },
                    jump: { _ in },
                    paneActivity: { _ in activity },
                    textCache: cache
                ),
                cacheableReadDelay: .zero
            )
        }

        let first = makeModel()
        first.open()
        try await waitUntil { reads.waiting.count == 2 }
        reads.release(still.id, lines: ["needle in the still pane"])
        reads.release(moving.id, lines: ["nothing yet"])
        try await waitUntil { !first.isReadingHistory }
        first.close()

        // The moving pane printed since; the still one did not.
        activity[moving.paneId] = Self.activity(at: 101)
        let second = makeModel()
        second.open()
        second.query = "needle"
        try await waitUntil { reads.waiting == [moving.id] }
        try await waitUntil { second.results.map(\.candidate.id) == [still.id] }
        #expect(readCount[still.id] == 1)

        reads.release(moving.id, lines: ["needle in the moving pane"])
        try await waitUntil { !second.isReadingHistory && second.results.count == 2 }
        #expect(readCount[moving.id] == 2)
        second.close()
    }

    @Test func textReadInTheSnapshotsOwnSecondIsReadAgain() async throws {
        // window_activity counts whole seconds, so output right after an early read can
        // leave it unchanged. A read that starts too soon after the snapshot is not kept.
        let pane = Self.pane(window: 1, name: "early", order: 0)
        let activity = [pane.paneId: Self.activity(at: 100)]
        let cache = RemoteTmuxFindWindowTextCache()
        let reads = ReadGate()
        var readCount = 0
        func makeModel() -> RemoteTmuxFindWindowModel {
            RemoteTmuxFindWindowModel(
                environment: .init(
                    candidates: { [pane] },
                    readText: { candidate, _ in
                        readCount += 1
                        return await reads.wait(for: candidate.id)
                    },
                    jump: { _ in },
                    paneActivity: { _ in activity },
                    textCache: cache
                ),
                cacheableReadDelay: .seconds(3_600)
            )
        }

        for opening in 1...2 {
            let model = makeModel()
            model.open()
            try await waitUntil { reads.waiting == [pane.id] }
            reads.release(pane.id, lines: ["text"])
            try await waitUntil { !model.isReadingHistory }
            model.close()
            #expect(readCount == opening)
        }
        #expect(cache.bytes == 0)
    }

    @Test func keptTextStaysUnderItsByteCapAndDropsClosedPanes() {
        let cache = RemoteTmuxFindWindowTextCache(maximumBytes: 10)
        let a = RemoteTmuxFindWindowCandidate.ID(hostKey: "h", paneId: 1)
        let b = RemoteTmuxFindWindowCandidate.ID(hostKey: "h", paneId: 2)
        let activity = Self.activity(at: 1)

        cache.store(Self.text("aaaaaa"), for: a, activity: activity)
        cache.store(Self.text("bbbbbb"), for: b, activity: activity)
        #expect(cache.text(for: a, activity: activity) != nil)
        #expect(cache.text(for: b, activity: activity) == nil)
        #expect(cache.bytes == 6)

        // A pane read again replaces its old text rather than adding to it.
        cache.store(Self.text("aaa"), for: a, activity: activity)
        cache.store(Self.text("bbbbbb"), for: b, activity: activity)
        #expect(cache.bytes == 9)

        cache.keepOnly([b])
        #expect(cache.text(for: a, activity: activity) == nil)
        #expect(cache.bytes == 6)
        #expect(cache.text(for: b, activity: Self.activity(at: 2)) == nil)
    }

    static func pane(window: Int, name: String, order: Int, focused: Bool = false) -> RemoteTmuxFindWindowCandidate {
        RemoteTmuxFindWindowCandidate(
            id: .init(hostKey: "build-host", paneId: window * 100 + 7),
            hostLabel: "build-host",
            sessionName: "work",
            windowId: window,
            windowName: name,
            paneIndex: 0,
            windowPaneCount: 1,
            paneTitle: "",
            intentionalPaneTitle: nil,
            workspaceId: UUID(),
            surfaceId: nil,
            order: order,
            isInFocusedWorkspace: focused
        )
    }

    static func activity(at second: Int) -> RemoteTmuxPaneActivity {
        RemoteTmuxPaneActivity(historySize: 10, paneWidth: 80, paneHeight: 24, isAlternateScreen: false, windowActivity: second)
    }

    static func text(_ line: String) -> RemoteTmuxPaneText {
        RemoteTmuxPaneText(lines: [line], paneWidth: 80, isTruncated: false)
    }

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
