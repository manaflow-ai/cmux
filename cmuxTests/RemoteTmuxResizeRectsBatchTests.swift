import CmuxRemoteSession
import Foundation
import Testing

#if canImport(cmux_DEV)
@testable import cmux_DEV
#elseif canImport(cmux)
@testable import cmux
#endif

/// How many rects queries a client resize costs on a host with hundreds of windows.
///
/// The fake host below answers the commands the connection actually queued, in order,
/// the way tmux does: a command's reply reflects the windows when tmux runs it and is
/// written after every notification tmux had already written. `%layout-change` lines
/// reach the connection over several reads of the stream, as they do from a real host.
@MainActor
@Suite struct RemoteTmuxResizeRectsBatchTests {
    @Test func twoOverlappingResizesOfSixHundredWindowsCostAHandfulOfQueries() {
        let host = FakeTmuxHost(windows: 600)
        let (connection, writer, pipe) = host.attachedConnection()
        defer { writer.close(); try? pipe.fileHandleForReading.close() }
        host.publishInitialTopology(connection)
        #expect(connection.windowsByID.count == 600)

        var notifies = 0
        let token = connection.addObserver(onTopologyChanged: { notifies += 1 })
        defer { connection.removeObserver(token) }
        host.resetCounts()

        // The first resize: tmux re-lays out every window and announces each one.
        host.resize(columns: 166, rows: 51)
        // The connection reads two chunks of those announcements, then the drag sends a
        // second size before the rest have been read.
        host.deliver(reads: 2, to: connection)
        host.resize(columns: 165, rows: 54)
        host.deliverAll(to: connection)

        #expect(connection.pendingCommandKindsForTesting.isEmpty)
        #expect(connection.windowsByID.values.allSatisfy { $0.width == 165 && $0.height == 54 })
        // One resize must not cost one round trip per window, and the second resize
        // during the first must not double the work.
        #expect(host.perWindowQueries == 0, "per-window rects queries: \(host.perWindowQueries)")
        #expect(host.sessionQueries <= 2, "session rects queries: \(host.sessionQueries)")
        // Each reply republishes and rebuilds the mirrors, so the count of topology
        // notifications is the count of rebuilds the resize costs.
        #expect(notifies <= 2, "topology notifications: \(notifies)")
    }

    @Test func aResizeThatChangesAFewWindowsPerReadStillCostsAHandfulOfQueries() {
        let host = FakeTmuxHost(windows: 300)
        let (connection, writer, pipe) = host.attachedConnection()
        defer { writer.close(); try? pipe.fileHandleForReading.close() }
        host.publishInitialTopology(connection)
        var notifies = 0
        let token = connection.addObserver(onTopologyChanged: { notifies += 1 })
        defer { connection.removeObserver(token) }
        host.resetCounts()

        // Most windows hold their own size claim, so a client resize changes one window in
        // ten, and each read of the announcements carries one or two changed windows.
        let changed = host.windowIds.enumerated().filter { $0.offset % 10 == 0 }.map(\.element)
        host.resize(windowIds: changed, columns: 150, rows: 45)
        host.deliverAll(to: connection)

        #expect(changed.allSatisfy { connection.windowsByID[$0]?.width == 150 })
        #expect(
            host.perWindowQueries + host.sessionQueries <= 4,
            "rects queries: \(host.perWindowQueries) per-window, \(host.sessionQueries) session"
        )
        #expect(notifies <= 4, "topology notifications: \(notifies)")
    }

    @Test func layoutAnnouncementsThatRepeatThePublishedLayoutCostNoQuery() {
        let host = FakeTmuxHost(windows: 300)
        let (connection, writer, pipe) = host.attachedConnection()
        defer { writer.close(); try? pipe.fileHandleForReading.close() }
        host.publishInitialTopology(connection)
        var notifies = 0
        let token = connection.addObserver(onTopologyChanged: { notifies += 1 })
        defer { connection.removeObserver(token) }
        host.resetCounts()

        // A size claim for one window: tmux announces every window of the session, and
        // all but the claimed one repeat the layout cmux already published.
        host.resize(windowIds: [host.windowIds[7]], columns: 120, rows: 40)
        host.deliverAll(to: connection)

        #expect(host.perWindowQueries + host.sessionQueries == 1)
        #expect(connection.windowsByID[host.windowIds[7]]?.width == 120)
        #expect(notifies == 1)
    }

    @Test func layoutThatArrivesWhileItsWindowsFetchIsInFlightIsCoveredByThatReply() {
        let host = FakeTmuxHost(windows: 3)
        let (connection, writer, pipe) = host.attachedConnection()
        defer { writer.close(); try? pipe.fileHandleForReading.close() }
        host.publishInitialTopology(connection)
        host.resetCounts()
        let window = host.windowIds[1]

        host.resize(windowIds: [window], columns: 90, rows: 30)
        host.deliver(reads: 1, to: connection)
        // The fetch for the first layout is out; a second layout for the same window
        // arrives before its reply. That reply comes after the second announcement in
        // the stream, so it already carries the second layout's rects.
        host.resize(windowIds: [window], columns: 100, rows: 30)
        host.deliverAll(to: connection)

        #expect(host.perWindowQueries == 1, "per-window rects queries: \(host.perWindowQueries)")
        #expect(connection.windowsByID[window]?.width == 100)
        #expect(connection.hasPendingLayout(windowId: window) == false)
    }

    @Test func aSmallLayoutChangeKeepsItsOwnQuery() {
        let host = FakeTmuxHost(windows: 400)
        let (connection, writer, pipe) = host.attachedConnection()
        defer { writer.close(); try? pipe.fileHandleForReading.close() }
        host.publishInitialTopology(connection)
        host.resetCounts()

        host.resize(windowIds: [host.windowIds[3], host.windowIds[9]], columns: 70, rows: 20)
        host.deliverAll(to: connection)

        // Two windows changed: two small queries, not the whole session's panes.
        #expect(host.perWindowQueries == 2)
        #expect(host.sessionQueries == 0)
        #expect(connection.windowsByID[host.windowIds[9]]?.width == 70)
    }

    @Test func aWindowMissingFromTheSessionReplyIsAskedForOnItsOwn() {
        let host = FakeTmuxHost(windows: 40)
        let (connection, writer, pipe) = host.attachedConnection()
        defer { writer.close(); try? pipe.fileHandleForReading.close() }
        host.publishInitialTopology(connection)
        host.resetCounts()

        let hidden = host.windowIds[5]
        host.windowsMissingFromSessionReplies = [hidden]
        host.resize(columns: 150, rows: 45)
        host.deliverAll(to: connection)

        #expect(host.sessionQueries == 1)
        #expect(host.perWindowQueries == 1)
        #expect(connection.windowsByID.values.allSatisfy { $0.width == 150 })
        #expect(connection.pendingCommandKindsForTesting.isEmpty)
    }

    @Test func aLayoutWhoseRectsQueriesFailedIsFetchedWhenAnnouncedAgain() {
        let host = FakeTmuxHost(windows: 3)
        let (connection, writer, pipe) = host.attachedConnection()
        defer { writer.close(); try? pipe.fileHandleForReading.close() }
        host.publishInitialTopology(connection)
        let window = host.windowIds[1]

        // Both rects queries for the new layout fail, so the window keeps the layout it
        // had. That layout did not come from the new announcement.
        host.windowsAnsweringRectsWithErrors = [window]
        host.resize(windowIds: [window], columns: 90, rows: 30)
        host.deliverAll(to: connection)
        #expect(connection.windowsByID[window]?.width == 80)
        #expect(connection.hasPendingLayout(windowId: window) == false)

        // tmux announces the same layout again after the next size claim. It is still
        // unverified, so it needs a fetch.
        host.windowsAnsweringRectsWithErrors = []
        host.resetCounts()
        host.resize(windowIds: [], columns: 90, rows: 30)
        host.deliverAll(to: connection)

        #expect(host.perWindowQueries == 1, "per-window rects queries: \(host.perWindowQueries)")
        #expect(connection.windowsByID[window]?.width == 90)
    }

    @Test func attachingToHundredsOfWindowsReadsTheirRectsInOneQuery() {
        let host = FakeTmuxHost(windows: 500)
        let (connection, writer, pipe) = host.attachedConnection()
        defer { writer.close(); try? pipe.fileHandleForReading.close() }
        var notifies = 0
        let token = connection.addObserver(onTopologyChanged: { notifies += 1 })
        defer { connection.removeObserver(token) }

        host.publishInitialTopology(connection)

        #expect(connection.windowsByID.count == 500)
        #expect(host.perWindowQueries + host.sessionQueries <= 1)
    }
}

/// A tmux server holding single-pane windows, answering a connection's commands in
/// order through the connection's real stream reader.
@MainActor
private final class FakeTmuxHost {
    let windowIds: [Int]
    private var sizes: [Int: (columns: Int, rows: Int)] = [:]
    /// Output tmux has written that the connection has not read yet.
    private var output: [String] = []
    /// How many queued commands already have their reply in `output`.
    private var answeredUnread = 0
    private var commandNumber = 1000
    /// Announcement lines per read of the stream; a real host delivers a resize's
    /// announcements over many reads.
    let linesPerRead = 15
    var windowsMissingFromSessionReplies: Set<Int> = []
    var windowsAnsweringRectsWithErrors: Set<Int> = []
    private(set) var perWindowQueries = 0
    private(set) var sessionQueries = 0

    init(windows: Int) {
        windowIds = (1...windows).map { $0 * 3 }
        for id in windowIds { sizes[id] = (80, 24) }
    }

    func attachedConnection() -> (RemoteTmuxControlConnection, RemoteTmuxControlPipeWriter, Pipe) {
        let connection = RemoteTmuxControlConnection(
            host: RemoteTmuxHost(destination: "user@host"), sessionName: "work"
        )
        let pipe = Pipe()
        // Nothing reads commands off a real stdin here; drain them so the writer never
        // backs up into a reconnect.
        pipe.fileHandleForReading.readabilityHandler = { _ = $0.availableData }
        let writer = RemoteTmuxControlPipeWriter(
            handle: pipe.fileHandleForWriting,
            label: "remote-tmux-resize-rects-batch-test",
            maxPendingBytes: 1 << 26,
            onFailure: {}
        )
        connection.installStdinWriterForTesting(writer)
        connection.handleMessageForTesting(.enter)
        connection.handleMessageForTesting(.commandResult(commandNumber: 0, lines: [], isError: false))
        return (connection, writer, pipe)
    }

    func resetCounts() {
        perWindowQueries = 0
        sessionQueries = 0
    }

    private func paneId(_ windowId: Int) -> Int { windowId + 1 }

    private func layout(_ windowId: Int) -> String {
        let size = sizes[windowId]!
        return "b25d,\(size.columns)x\(size.rows),0,0,\(paneId(windowId))"
    }

    private func paneLine(_ windowId: Int) -> String {
        let size = sizes[windowId]!
        return "%\(paneId(windowId)) 0 0 \(size.columns) \(size.rows) 1 off :sh"
    }

    /// The initial list-windows and the rects it stages, answered until nothing is queued.
    func publishInitialTopology(_ connection: RemoteTmuxControlConnection) {
        deliverAll(to: connection)
    }

    /// Resizes windows (all of them by default) and writes the `%layout-change` tmux sends
    /// after any `refresh-client -C`: one for every window of the session, changed or not.
    func resize(windowIds changed: [Int]? = nil, columns: Int, rows: Int) {
        for id in changed ?? windowIds { sizes[id] = (columns, rows) }
        for id in windowIds {
            output.append("%layout-change @\(id) \(layout(id)) \(layout(id)) *")
        }
    }

    /// Writes the replies of every queued command tmux has not answered yet, in order.
    private func answerQueuedCommands(_ connection: RemoteTmuxControlConnection) {
        let kinds = connection.pendingCommandKindsForTesting
        guard kinds.count > answeredUnread else { return }
        for kind in kinds[answeredUnread...] {
            var lines: [String] = []
            var isError = false
            switch kind {
            case .listWindows:
                lines = windowIds.map { "@\($0) \(layout($0)) \(layout($0)) [] w\($0)" }
            case let .paneRects(windowId, _):
                perWindowQueries += 1
                if windowsAnsweringRectsWithErrors.contains(windowId) {
                    isError = true
                    lines = ["can't find pane"]
                } else if sizes[windowId] != nil {
                    lines = [paneLine(windowId)]
                }
            default:
                // A session query is matched by name so this file builds before the
                // command kind exists.
                if String(describing: kind).hasPrefix("sessionPaneRects") {
                    sessionQueries += 1
                    lines = windowIds
                        .filter { !windowsMissingFromSessionReplies.contains($0) }
                        .map { "@\($0) \(paneLine($0))" }
                }
            }
            commandNumber += 1
            output.append("%begin 1796000000 \(commandNumber) 1")
            output.append(contentsOf: lines)
            output.append("%\(isError ? "error" : "end") 1796000000 \(commandNumber) 1")
            answeredUnread += 1
        }
    }

    /// Hands the connection `reads` reads of output, tmux answering whatever the
    /// connection queued after each one.
    func deliver(reads: Int, to connection: RemoteTmuxControlConnection) {
        for _ in 0..<reads {
            answerQueuedCommands(connection)
            guard !output.isEmpty else { return }
            let count = min(linesPerRead, output.count)
            let chunk = Array(output.prefix(count))
            output.removeFirst(count)
            answeredUnread -= chunk.filter { $0.hasPrefix("%end ") || $0.hasPrefix("%error ") }.count
            connection.ingest(Data((chunk.joined(separator: "\n") + "\n").utf8))
        }
    }

    func deliverAll(to connection: RemoteTmuxControlConnection) {
        var guardReads = 0
        while guardReads < 100_000 {
            answerQueuedCommands(connection)
            if output.isEmpty { return }
            deliver(reads: 1, to: connection)
            guardReads += 1
        }
        Issue.record("the fake host never went quiet")
    }
}
