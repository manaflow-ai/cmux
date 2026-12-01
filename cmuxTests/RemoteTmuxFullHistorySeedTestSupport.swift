import CmuxRemoteSession
import Foundation
import Testing

#if canImport(cmux_DEV)
@testable import cmux_DEV
#elseif canImport(cmux)
@testable import cmux
#endif

/// The connection, pipe and replies the full-history load suites drive: a connection
/// attached over a pipe, the queries a load sends answered in order, and a session mirror
/// holding pane 7 when a test needs a surface.
@MainActor
protocol RemoteTmuxFullHistorySeedTesting {}

@MainActor
extension RemoteTmuxFullHistorySeedTesting {
    typealias Fixture = RemoteTmuxFullHistorySeedFixture
    typealias HeldMirror = RemoteTmuxFullHistoryHeldMirror

    /// A session mirror whose window 1 holds pane 7 on an 80x24 grid, with every command
    /// its attach sent answered.
    func mirrorHoldingPane7(_ fixture: Fixture) -> HeldMirror {
        fixture.connection.windowsByID[1] = Self.window(columns: 80, rows: 24)
        fixture.connection.windowOrder = [1]
        fixture.connection.recordPublishedPaneOwnership(windowId: 1, paneIds: [7])
        let manager = TabManager(autoWelcomeIfNeeded: false)
        let workspace = manager.selectedWorkspace!
        workspace.isRemoteTmuxMirror = true
        let sessionMirror = RemoteTmuxSessionMirror(
            host: fixture.connection.host,
            sessionName: "work",
            connection: fixture.connection,
            tabManager: manager,
            workspace: workspace
        )
        var number = 20
        while !fixture.connection.pendingCommandKindsForTesting.isEmpty {
            fixture.reply(number: number, lines: [])
            number += 1
        }
        _ = fixture.pipe.fileHandleForReading.availableData
        sessionMirror.clearPendingPaneSeedDeliveries()
        return HeldMirror(mirror: sessionMirror, manager: manager, workspace: workspace)
    }

    /// Collects nothing and paints every seed, standing in for a mirror whose surface
    /// takes the rows at once. Remove the returned observer when the test ends.
    func paintingEverySeed(_ fixture: Fixture) -> UUID {
        fixture.connection.addObserver(onPaneSeed: { _, seed in
            if let deliveryID = seed.deliveryID {
                fixture.connection.settlePaneSeedDelivery(deliveryID, painted: true)
            }
        })
    }

    /// Publishes a grid for pane 7 larger than any surface here has applied.
    func publishLaggingGrid(on connection: RemoteTmuxControlConnection) {
        connection.windowsByID[1] = Self.window(columns: 400, rows: 200)
    }

    static func window(columns: Int, rows: Int) -> RemoteTmuxWindow {
        RemoteTmuxWindow(
            id: 1,
            width: columns,
            height: rows,
            layout: RemoteTmuxLayoutNode(width: columns, height: rows, x: 0, y: 0, content: .pane(7))
        )
    }

    static func seed(_ kind: RemoteTmuxPaneSeedKind) -> RemoteTmuxPaneSeed {
        RemoteTmuxPaneSeed(kind: kind, discardedOutput: [], snapshot: Data("rows".utf8), catchUpOutput: [], state: Data())
    }

    /// One row as `capture-pane -e` writes it when every cell changes its 24-bit
    /// foreground and background: an SGR sequence ahead of each character.
    static func denseColorRow(width: Int) -> String {
        (0..<width).map { cell in
            let red = cell % 256, green = (cell * 7) % 256, blue = (cell * 13) % 256
            return "\u{1b}[38;2;\(red);\(green);\(blue);48;2;\(blue);\(red);\(green)mx"
        }.joined()
    }

    /// The history rows the `capture-pane -S … -E …` commands in `text` ask for.
    static func requestedHistoryRows(in text: String, historySize: Int) -> Int {
        text.matches(of: #/capture-pane -p -e -S (-\d*) -E (-\d+)/#).map { match in
            let top = match.1 == "-" ? historySize : -(Int(match.1) ?? 0)
            let bottom = -(Int(match.2) ?? 0)
            return max(0, top - bottom + 1)
        }.reduce(0, +)
    }

    /// Answers a reseed's queries until it sends its seed queue: the pane's shape, then
    /// `sampleRow` for every row any other query captures. Returns what it wrote: the
    /// shape query, every other query, and the queue.
    func answerQueriesUntilTheSeedQueue(
        _ fixture: Fixture,
        shape: String,
        sampleRow: String
    ) async throws -> (shape: String, queries: [String], queue: String) {
        var shapeQuery = ""
        var queries: [String] = []
        var number = 40
        while true {
            try await waitForPendingCommands(on: fixture.connection) { kinds in
                kinds.contains { kind in
                    switch kind {
                    case .rawQuery, .paneState: return true
                    default: return false
                    }
                }
            }
            let text = String(decoding: fixture.pipe.fileHandleForReading.availableData, as: UTF8.self)
            let queued = fixture.connection.pendingCommandKindsForTesting.contains {
                if case .paneState = $0 { return true } else { return false }
            }
            if queued { return (shapeQuery, queries, text) }
            if text.contains("#{history_size}") {
                shapeQuery = text
                fixture.reply(number: number, lines: [shape])
            } else {
                queries.append(text)
                let rows = Self.requestedHistoryRows(in: text, historySize: 0)
                fixture.reply(number: number, lines: Array(repeating: sampleRow, count: rows))
            }
            number += 1
        }
    }

    /// Answers every queued seed command, history chunks in order, starting at
    /// command 41. With `failing`, the command at that position gets the error and,
    /// as tmux does, nothing after it gets a reply.
    func replyToSeedQueue(
        _ fixture: Fixture,
        history: [[String]],
        alternateScreen: Bool = false,
        failing: (position: Int, error: String)? = nil
    ) {
        var number = 41
        var chunks = history[...]
        for (position, kind) in fixture.connection.pendingCommandKindsForTesting.enumerated() {
            if let failing, position == failing.position {
                fixture.connection.handleMessageForTesting(
                    .commandResult(commandNumber: number, lines: [failing.error], isError: true)
                )
                return
            }
            let lines: [String]
            switch kind {
            case .paneAltScreen: lines = [alternateScreen ? "1" : "0"]
            case .capturePaneHistory: lines = chunks.popFirst() ?? []
            case .capturePane: lines = ["screen"]
            case .paneState: lines = [Self.paneStateLine(cursorX: 0, cursorY: 0)]
            default: lines = []
            }
            fixture.reply(number: number, lines: lines)
            number += 1
        }
    }

    // MARK: - Fixture

    func waitForPendingCommands(
        on connection: RemoteTmuxControlConnection,
        until condition: ([RemoteTmuxControlCommandKind]) -> Bool
    ) async throws {
        // The reseed runs on the main actor too; sleeping hands it the turn it
        // needs to send its next command. Bounded by the clock so a regression fails.
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if condition(connection.pendingCommandKindsForTesting) { return }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        if condition(connection.pendingCommandKindsForTesting) { return }
        Issue.record("pending commands never matched: \(connection.pendingCommandKindsForTesting)")
        throw CancellationError()
    }

    static func paneStateLine(cursorX: Int, cursorY: Int) -> String {
        "cursor_x=\(cursorX),cursor_y=\(cursorY),"
            + "scroll_region_upper=0,scroll_region_lower=23,"
            + "cursor_flag=1,insert_flag=0,keypad_cursor_flag=0,keypad_flag=0,"
            + "wrap_flag=1,origin_flag=0,pane_height=24,"
            + "mouse_all_flag=0,mouse_button_flag=0,mouse_standard_flag=0,"
            + "mouse_sgr_flag=0,mouse_utf8_flag=0"
    }

    func attachedConnection(
        pendingPaneSeedByteLimit: Int = RemoteTmuxControlConnection.maximumPendingPaneSeedBytes,
        fullHistoryByteBudget: Int = RemoteTmuxControlConnection.maximumFullHistoryBytes
    ) -> Fixture {
        let connection = RemoteTmuxControlConnection(
            host: RemoteTmuxHost(destination: "full-history.test"),
            sessionName: "work",
            pendingPaneSeedByteLimit: pendingPaneSeedByteLimit
        )
        connection.fullHistorySeeds.byteBudget = fullHistoryByteBudget
        let pipe = Pipe()
        let writer = RemoteTmuxControlPipeWriter(
            handle: pipe.fileHandleForWriting,
            label: "remote-tmux-full-history-test",
            maxPendingBytes: 1 << 16,
            onFailure: {}
        )
        connection.installStdinWriterForTesting(writer)
        connection.handleMessageForTesting(.enter)
        connection.handleMessageForTesting(.commandResult(commandNumber: 0, lines: [], isError: false))
        // Answer whatever the attach sent next (the window list, and any subscription), so each
        // test starts from an empty queue.
        var number = 1
        while !connection.pendingCommandKindsForTesting.isEmpty {
            connection.handleMessageForTesting(.commandResult(commandNumber: number, lines: [], isError: false))
            number += 1
        }
        _ = pipe.fileHandleForReading.availableData
        return Fixture(connection: connection, writer: writer, pipe: pipe)
    }
}

struct RemoteTmuxFullHistorySeedFixture {
    let connection: RemoteTmuxControlConnection
    let writer: RemoteTmuxControlPipeWriter
    let pipe: Pipe

    @MainActor func reply(number: Int, lines: [String]) {
        connection.handleMessageForTesting(
            .commandResult(commandNumber: number, lines: lines, isError: false)
        )
    }

    @MainActor func close() {
        connection.stop()
        writer.close()
        try? pipe.fileHandleForReading.close()
    }
}

/// A mirror with the tab manager and workspace it holds only weakly, so a test keeps
/// them alive for as long as it keeps this.
struct RemoteTmuxFullHistoryHeldMirror {
    let mirror: RemoteTmuxSessionMirror
    let manager: TabManager
    let workspace: Workspace

    @MainActor func close() {
        mirror.detachObserver()
        withExtendedLifetime((manager, workspace)) {}
    }
}
