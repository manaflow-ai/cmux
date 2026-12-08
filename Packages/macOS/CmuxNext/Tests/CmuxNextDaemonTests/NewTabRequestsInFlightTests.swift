import CmuxNextCompat
import Foundation
import Testing
@testable import CmuxNextDaemon

/// A burst of New Terminal Tabs (Ctrl-`): every `new-tab` request is on the wire before any reply (create-burst, 2026-12-07).
///
/// The report: "Terminal tab creation persists a few secs after I remove my fingers from spamming ctrl+`". Each New
/// Terminal Tab sent its `new-tab` only after the reply to the one before it, so a burst made one tab for each round
/// trip of the daemon. Now it waits only until the request before it went to the socket (``RequestWritten``, signalled
/// inside the transport's write), never for that request's reply. The rows:
///
/// On the wire, a real ``DaemonConnection`` against a stub daemon that holds every `new-tab` reply until told:
/// - (a) 8 sends chained as the app chains them put 8 lines on the wire, in the order of the sends, with no reply sent.
///   The replies then come in reverse, one at a time, and each send returns the surface made for its own terminal id.
/// - (b) The same sends chained as before the change (each after the END of the one before) put 1 line on the wire.
/// - (c) A refused create fails alone: send 3 of 5 throws the daemon's error while 4 and 5 are already written, and
///   1, 2, 4, 5 return their tabs. A send that fails before any write (it names a stand-in pane) keeps no later one.
///
/// In the store, with no socket:
/// - (d) The daemon's tabs reach the store in four orders. Each is paired with the stand-in that chose its terminal id
///   (`ProvisionalTab.matched`, `claimTerminal`), never with the oldest waiting one.
/// - (e) A refused create takes back its own stand-in only; the others pair with their own tabs afterwards.
///
/// Limits:
/// - The daemon is a stub. That cmux-tui makes one connection's tabs, and answers them, in the order of their requests
///   is its own property: `cmux-tui-core/src/server/terminal_create.rs` (`submit_creation`, `commit_ready_creations`,
///   `OrderedReplySink`), tested there by `pipelined_new_tabs_start_hosts_in_parallel_in_request_order` and, for a
///   create that ends badly, `prelaunch_panic_drains_queued_creation_and_unblocks_layout_barrier`. The stub's reversed
///   replies are an order cmux-tui never gives; they show that the app needs no order of replies.
/// - The chain of rows a to c is this file's copy of the app's two lines (`PaneController.newTerminalTabNow`'s wait,
///   `NewTerminalTabCommand.intendNow`'s signal when the request ended): this target does not link the app. The app's
///   own chain runs in `NewTabKeysRunInTheirOwnTurnTests`.
/// - The store puts a daemon tab at the daemon's index, not where its stand-in stood. With cmux-tui's order the two
///   are one place; in the other orders of row d (none of them cmux-tui's) the pane ends in the daemon's order.
@MainActor @Suite(.timeLimit(.minutes(1))) struct NewTabRequestsInFlightTests {
    private static let pane = PaneID(rawValue: 3), refusal = "no room for another terminal"
    /// The longest wait for what must come (it takes a few ms), and how long row b watches for a line that must not.
    private static let reach: Duration = .seconds(10), quiet: Duration = .milliseconds(300)

    // MARK: Part 1, on the wire
    /// (a) "N requests are on the wire before any reply", and a reply ends the send that asked, wherever it arrives.
    @Test func aBurstOfNewTabsIsOnTheWireBeforeAnyReply() async throws {
        let daemon = try HoldingStubDaemon()
        defer { daemon.stop() }
        let connection = try await Self.connected(to: daemon)
        let count = 8
        let burst = Self.start(Array(repeating: Self.pane, count: count), on: connection)
        await Self.reached { daemon.newTabs.count >= count }
        let arrived = daemon.newTabs
        #expect(Self.sends(arrived, of: burst) == Array(1...count),
                "with every reply held the daemon got new-tab for sends \(Self.sends(arrived, of: burst)); wanted all \(count), in the order of the sends")
        let ids = arrived.map(\.id)
        #expect(ids == ids.sorted(), "the request ids on the wire are \(ids); wanted them rising, as the transport gives them in write order")
        // No reply was sent and no send ended, so each signal seen here is the transport's own, from inside its write.
        let signalled = await Self.reached { burst.signalled.count == count }
        #expect(signalled, "the writes of sends \(burst.signalled.sorted().map { $0 + 1 }) were signalled; wanted all \(count) before any reply")
        #expect(daemon.answered.isEmpty && burst.outcomes.isEmpty,
                "before any reply was let go the daemon had answered \(daemon.answered.count) new-tab and \(burst.outcomes.count) sends had ended; wanted 0 and 0")
        // The replies come in reverse, the next one only after the send that the last one answered has returned.
        for place in (0..<count).reversed() {
            daemon.answer(burst.terminals[place])
            let returned = await Self.reached { burst.outcomes[place] != nil }
            #expect(returned && burst.outcomes.count == count - place,
                    "after the reply to send \(place + 1) the sends that ended are \(burst.outcomes.keys.sorted().map { $0 + 1 }); wanted send \(place + 1) and those answered before it")
            if !returned { break }
        }
        for place in 0..<count { Self.expectOwnSurface(burst, place, of: arrived) }
        await connection.close()
    }

    /// (b) "The old order": chained on the END of the send before, a burst is one `new-tab` for each round trip.
    @Test func chainedOnTheReplyOnlyOneNewTabIsOnTheWire() async throws {
        let daemon = try HoldingStubDaemon()
        defer { daemon.stop() }
        let connection = try await Self.connected(to: daemon)
        let burst = Self.start(Array(repeating: Self.pane, count: 8), on: connection, afterReply: true)
        await Self.reached { !daemon.newTabs.isEmpty }
        // test: only a wait can show that a line did NOT come. This one watches for `quiet` (row a's 8 lines take a few ms) and ends at once on a second line.
        let second = await Self.reached(within: Self.quiet) { daemon.newTabs.count >= 2 }
        #expect(!second && Self.sends(daemon.newTabs, of: burst) == [1],
                "with every reply held the old chain put sends \(Self.sends(daemon.newTabs, of: burst)) on the wire; wanted send 1 alone")
        // One reply lets one more request out, so the chain was alive and waiting for that reply.
        daemon.answer(burst.terminals[0])
        await Self.reached { daemon.newTabs.count >= 2 }
        #expect(Self.sends(daemon.newTabs, of: burst) == [1, 2],
                "after the reply to send 1 the old chain had sends \(Self.sends(daemon.newTabs, of: burst)) on the wire; wanted 1 and 2")
        await connection.close()
    }

    /// (c) "A create that fails stands alone": the daemon refuses send 3 while sends 4 and 5 are already written.
    @Test func aRefusedNewTabFailsAloneWhileTheLaterOnesAreWritten() async throws {
        let daemon = try HoldingStubDaemon()
        defer { daemon.stop() }
        let connection = try await Self.connected(to: daemon)
        let count = 5, refused = 2
        let burst = Self.start(Array(repeating: Self.pane, count: count), on: connection)
        await Self.reached { daemon.newTabs.count >= count }
        let arrived = daemon.newTabs
        #expect(Self.sends(arrived, of: burst) == Array(1...count),
                "before the refusal the daemon had new-tab for sends \(Self.sends(arrived, of: burst)); wanted all \(count), sends 4 and 5 written while send 3 waits")
        daemon.answer(burst.terminals[refused], refusing: Self.refusal)
        await Self.reached { burst.outcomes[refused] != nil }
        #expect(burst.outcomes.keys.sorted() == [refused],
                "the refusal of send 3 ended sends \(burst.outcomes.keys.sorted().map { $0 + 1 }); wanted send 3 alone")
        let wanted = DaemonError.command(cmd: "new-tab", message: Self.refusal, code: nil)
        #expect((Self.failure(burst, refused) as? DaemonError) == wanted,
                "send 3 \(Self.ending(burst, refused)); wanted the daemon's own refusal of new-tab, \"\(Self.refusal)\"")
        // Sends 4 and 5 first, then 1 and 2: each is answered all the same.
        for place in [3, 4, 0, 1] { daemon.answer(burst.terminals[place]) }
        await Self.reached { burst.outcomes.count == count }
        for place in 0..<count where place != refused { Self.expectOwnSurface(burst, place, of: arrived) }
        await connection.close()
    }

    /// (c) A send that fails before any write keeps no later one. Send 2 names a stand-in pane (2^62 or above), so
    /// `DaemonRequestExecutor` throws `PaneNotReady` while it encodes the line, before the write and before the
    /// transport's signal: only the sender's own signal at the request's end lets send 3 go.
    @Test func aSendThatFailsBeforeItsWriteKeepsNoLaterOne() async throws {
        let daemon = try HoldingStubDaemon()
        defer { daemon.stop() }
        let connection = try await Self.connected(to: daemon)
        let standIn = PaneID(rawValue: ProvisionalPane.firstHandle + 1)
        let burst = Self.start([Self.pane, standIn, Self.pane], on: connection)
        await Self.reached { daemon.newTabs.count >= 2 }
        let arrived = daemon.newTabs
        #expect(Self.sends(arrived, of: burst) == [1, 3],
                "the daemon got new-tab for sends \(Self.sends(arrived, of: burst)); wanted 1 and 3: send 2 is never sent, and send 3 does not wait for it")
        #expect(Self.failure(burst, 1) is PaneNotReady, "send 2 \(Self.ending(burst, 1)); wanted PaneNotReady, thrown before any write")
        for place in [0, 2] { daemon.answer(burst.terminals[place]) }
        await Self.reached { burst.outcomes.count == 3 }
        for place in [0, 2] { Self.expectOwnSurface(burst, place, of: arrived) }
        #expect(Self.sends(daemon.newTabs, of: burst) == [1, 3],
                "after every send ended the daemon had new-tab for sends \(Self.sends(daemon.newTabs, of: burst)); wanted 1 and 3 only")
        await connection.close()
    }

    // MARK: Part 2, in the store
    /// The orders the daemon's `tab-added` events reach the store in, as batches of creates (0-based): in order;
    /// reversed; 2, 1, 4, 3; two in one batch (the second batch crossed).
    nonisolated static let deliveries: [[[Int]]] = [[[0], [1], [2], [3]], [[3], [2], [1], [0]], [[1], [0], [3], [2]], [[0, 1], [3, 2]]]

    /// (d) "Swaps pair by terminal id, not by arrival position": four stand-ins in one pane, then the daemon's tabs,
    /// each followed by its reply. ``StandInRun/check(_:)`` says what holds after each step.
    @Test(arguments: NewTabRequestsInFlightTests.deliveries)
    func eachDaemonTabPairsWithTheStandInOfItsTerminalID(delivery: [[Int]]) {
        var run = StandInRun(creates: 4)
        run.check("after the four creates")
        for batch in delivery {
            run.daemonMakes(batch)
            run.check("after tab-added for creates \(batch.map { $0 + 1 })")
            for place in batch {
                run.replyArrives(for: place)
                run.check("after the reply to create \(place + 1)")
            }
        }
        run.expectAllAnswered()
    }

    /// (e) "A refused create takes back only its own stand-in": create 2's request failed (row c), so
    /// `DaemonService.intendNowReporting` rejects its intent. Creates 1, 3 and 4 then pair with their own tabs.
    @Test func aRefusedCreateTakesBackOnlyItsOwnStandIn() {
        var run = StandInRun(creates: 4)
        run.refused = [1]
        run.store.rejectIntent(run.transactions[1])
        run.check("after the refusal of create 2")
        for place in [0, 2, 3] {
            run.daemonMakes([place])
            run.check("after tab-added for create \(place + 1)")
            run.replyArrives(for: place)
            run.check("after the reply to create \(place + 1)")
        }
        run.expectAllAnswered()
    }

    // MARK: The burst
    /// A real ``DaemonConnection`` on the stub's socket, past its handshake. The stub's `identify` lists
    /// `terminal-placement-env-v1`, so `newTab` sends the one request that carries the client's terminal id.
    private static func connected(to daemon: HoldingStubDaemon) async throws -> DaemonConnection {
        let connection = DaemonConnection(endpoint: DaemonEndpoint(socketPath: daemon.path), configuration: .init(requiredCapabilities: [], terminalEnvironment: nil))
        try await connection.start()
        return connection
    }

    private static func terminalOptions(_ terminal: TerminalID) -> SpawnOptions {
        var options = SpawnOptions(cwd: "/tmp")
        options.terminalID = terminal
        return options
    }

    /// Starts one New Terminal Tab for each pane of `panes`, all in this turn of the main actor, chained as the app
    /// chains them. `afterReply`: the chain before the change, each send after the end of the one before it.
    private static func start(_ panes: [PaneID], on connection: DaemonConnection, afterReply: Bool = false) -> Burst {
        let burst = Burst(sends: panes.count)
        var previous: Task<Void, Never>?
        for (place, pane) in panes.enumerated() {
            let mine = burst.written[place], options = terminalOptions(burst.terminals[place]), before = previous
            let sentBefore = place > 0 && !afterReply ? burst.written[place - 1] : nil
            Task { await mine.settled(); burst.signalled.insert(place) }
            previous = Task {
                // `PaneController.newTerminalTabNow` (PaneController+Intents.swift), word for word.
                if let sentBefore { await sentBefore.settled() } else { await before?.value }
                defer { mine.signal() } // `NewTerminalTabCommand.intendNow`: the request ended, written or not
                do {
                    let created = try await connection.newTab(in: pane, options: options, written: mine)
                    burst.outcomes[place] = .success(created)
                } catch { burst.outcomes[place] = .failure(error) }
            }
        }
        return burst
    }

    /// Polls `condition` every 5 ms and returns when it holds; false when it did not within `limit` (``reach`` when
    /// none is given). Every wait of this suite is this one.
    @discardableResult private static func reached(within limit: Duration? = nil, _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: limit ?? Self.reach)
        while !condition() {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(5)) // test: the stub's thread and the sends' tasks write what this reads
        }
        return true
    }

    /// The sends (1-based) whose terminal ids `lines` name, in the order of the lines; 0 for an id that no send chose.
    private static func sends(_ lines: [HoldingStubDaemon.NewTab], of burst: Burst) -> [Int] {
        lines.map { line in (burst.terminals.firstIndex { $0.rawValue == line.terminal } ?? -1) + 1 }
    }

    /// The error send `place` threw; nil when it returned or has not ended.
    private static func failure(_ burst: Burst, _ place: Int) -> (any Error)? {
        if case .failure(let error)? = burst.outcomes[place] { error } else { nil }
    }

    /// How send `place` ended, in words.
    private static func ending(_ burst: Burst, _ place: Int) -> String {
        switch burst.outcomes[place] {
        case .success(let created)?: "returned surface \(created.surface.rawValue)"
        case .failure(let error)?: "threw \(error)"
        case nil: "has not ended"
        }
    }

    /// Send `place` returned the surface the daemon made for the terminal id that send chose, and that terminal id: a
    /// reply is matched to its request, not to its place among the replies.
    private static func expectOwnSurface(_ burst: Burst, _ place: Int, of arrived: [HoldingStubDaemon.NewTab]) {
        let terminal = burst.terminals[place]
        let made = arrived.first { $0.terminal == terminal.rawValue }?.surface
        let created: SurfaceCreated? = if case .success(let value)? = burst.outcomes[place] { value } else { nil }
        #expect(created?.surface.rawValue == made && created?.terminalID == terminal,
                "send \(place + 1) \(ending(burst, place)) with terminal \(created?.terminalID?.rawValue ?? "none"); wanted surface \(made.map { String($0) } ?? "none") with terminal \(terminal.rawValue), its own")
    }
}

/// One burst of New Terminal Tabs, as the test reads it. Main-actor state, as the app's chain is.
@MainActor private final class Burst {
    /// The terminal id each send chose and the signal of its request's write, in the order of the sends.
    let terminals: [TerminalID], written: [RequestWritten]
    /// What each send ended with, by its place (0-based), and the places whose ``RequestWritten`` let its waiter go on.
    var outcomes: [Int: Result<SurfaceCreated, any Error>] = [:], signalled: Set<Int> = []
    init(sends count: Int) {
        terminals = (0..<count).map { _ in TerminalID.generate() }
        written = (0..<count).map { _ in RequestWritten() }
    }
}

/// Some New Terminal Tabs in one pane of a store with no connection, and the daemon's side of them driven by hand.
@MainActor private struct StandInRun {
    static let pane = PaneID(rawValue: 3), base = SurfaceID(rawValue: 4)
    let store: DaemonStore
    /// Each create's stand-in, terminal id and transaction, in the order of the creates.
    let standIns: [ProvisionalTab], terminals: [TerminalID], transactions: [ClientTransactionID]
    /// The creates (0-based) the daemon made a tab for, in the daemon's order, and the surface of each.
    var made: [Int] = [], surfaces: [Int: SurfaceID] = [:]
    /// The creates the daemon refused, and the sequence of the last event.
    var refused: Set<Int> = [], sequence: UInt64 = 0

    init(creates count: Int) {
        let store = DaemonStore(), pane = Self.pane
        let workspace = WorkspaceSnapshot(
            id: WorkspaceHandle(rawValue: 1), key: WorkspaceKey(rawValue: "00000000-0000-4000-8000-000000000001"), name: "1",
            screens: [ScreenSnapshot(id: ScreenID(rawValue: 2), active: true, activePane: pane, layout: .leaf(pane),
                                     panes: [PaneSnapshot(id: pane, tabs: [TabSnapshot(surface: Self.base)])])])
        store.apply(snapshot: DaemonTree(workspaceRevision: 1, workspaces: [workspace]))
        let standIns = (0..<count).map { _ in ProvisionalTab() }, terminals = (0..<count).map { _ in TerminalID.generate() }
        let transactions = (0..<count).map { _ in ClientTransactionID.generate() }
        // `NewTerminalTabCommand.intendNow`: the stand-in carries the terminal id that its request will name.
        for place in 0..<count {
            store.intend(.createTab(pane: pane, provisional: standIns[place].terminal(terminals[place], cwd: nil)), transaction: transactions[place])
        }
        self.store = store; self.standIns = standIns; self.terminals = terminals; self.transactions = transactions
    }

    /// The daemon makes the tabs of `places`, and their `tab-added` events reach the store in one batch. As `new-tab`'s
    /// do, they name no client transaction: only the terminal id says whose tab each is. `index` is the daemon's.
    mutating func daemonMakes(_ places: [Int]) {
        var batch: [DaemonEventEnvelope] = []
        for place in places {
            let surface = SurfaceID(rawValue: UInt64(101 + made.count))
            made.append(place); surfaces[place] = surface; sequence += 1
            let entity = TabSnapshot(surface: surface, terminalID: terminals[place], kind: .pty)
            batch.append(DaemonEventEnvelope(sequence: sequence, event: .tabAdded(TabDelta(
                workspace: WorkspaceHandle(rawValue: 1), screen: ScreenID(rawValue: 2), pane: Self.pane, surface: surface,
                index: made.count, entity: entity, clientTransactionID: nil))))
        }
        store.apply(batch: batch)
    }

    /// The reply to create `place`, as the app handles it: the settle sequence first (`DaemonService.intendNowReporting`),
    /// then the tab that the reply names (`NewTerminalTabCommand.Pending.send`).
    func replyArrives(for place: Int) {
        guard let surface = surfaces[place] else { return }
        store.noteSettled(transactions[place], at: sequence)
        ProvisionalTab.created(transactions[place], surface: surface, in: store)
    }

    /// The pane's tabs after the one it started with.
    var newTabs: [TabModel] { (store.pane(Self.pane)?.tabs ?? []).filter { $0.surface != Self.base } }
    /// The creates (1-based) whose terminal ids the pane's new tabs carry, in the pane's order; 0 for another tab.
    var shownCreates: [Int] { newTabs.map { tab in (terminals.firstIndex { $0 == tab.terminalID } ?? -1) + 1 } }

    /// What holds after every step: each create's terminal id shows once, on its own stand-in until the daemon's tab
    /// that carries it came and on that tab from then on (a refused create's shows nowhere), so the tab count never
    /// changes; the daemon's tabs stand in the daemon's order, then the waiting stand-ins in the order of their creates.
    func check(_ step: String) {
        let shown = newTabs, live = standIns.indices.filter { !refused.contains($0) }
        #expect(shown.count == live.count, "\(step): the pane shows \(shown.count) new tabs; wanted \(live.count), one for each create not refused")
        for place in standIns.indices {
            let mine = shown.filter { $0.terminalID == terminals[place] }.map(\.surface)
            let wanted = refused.contains(place) ? [] : [surfaces[place] ?? standIns[place].surface]
            let whose = refused.contains(place) ? "nowhere, it was refused" : surfaces[place] == nil ? "its own stand-in" : "the daemon's tab that carries it"
            #expect(mine == wanted,
                    "\(step): create \(place + 1)'s terminal id shows on surfaces \(mine.map { $0.rawValue }); wanted \(wanted.map { $0.rawValue }): \(whose)")
            guard let surface = surfaces[place] else { continue }
            let became = store.intentLog.replacement(ofStandIn: standIns[place].id)
            #expect(became == surface,
                    "\(step): the store says create \(place + 1)'s stand-in became surface \(became.map { String($0.rawValue) } ?? "none"); wanted \(surface.rawValue), the tab with its terminal id")
        }
        let order = made.map { $0 + 1 } + live.filter { surfaces[$0] == nil }.map { $0 + 1 }
        #expect(shownCreates == order,
                "\(step): the pane's new tabs are those of creates \(shownCreates); wanted \(order): the daemon's tabs in the daemon's order, then the waiting stand-ins in the order of their creates")
        #expect(store.mirrorViolations.isEmpty, "\(step): the store reports \(store.mirrorViolations); wanted no mirror violation")
    }

    /// Every create not refused was answered: no stand-in and no intent is left, and the pane's new tabs, by terminal
    /// id, are in the daemon's order (with cmux-tui, the order of the creates).
    func expectAllAnswered() {
        let waiting = newTabs.filter { ProvisionalTab.isProvisional(surface: $0.surface) }.count
        #expect(waiting == 0 && store.pendingIntents.isEmpty,
                "after every reply \(waiting) stand-ins show and \(store.pendingIntents.count) intents wait; wanted 0 and 0")
        let order = made.map { $0 + 1 }
        #expect(shownCreates == order, "at the end the pane's new tabs are those of creates \(shownCreates); wanted \(order), the order the daemon made them in")
    }
}

/// cmux-tui as far as rows a to c need it, on a Unix socket served by threads of the test process: it answers the
/// handshake at once, records each `new-tab` line as it arrives and answers one only when the test says so.
private nonisolated final class HoldingStubDaemon: @unchecked Sendable {  // the fd is written once in init and closed once in stop
    /// One `new-tab` line: its request id, the terminal id it names, the surface this daemon made for it, its socket.
    struct NewTab: Sendable { let id: UInt64, terminal: String, surface: UInt64, client: Int32 }
    private struct State { var lines: [NewTab] = [], answered: [UInt64] = [] }
    let path: String
    private let descriptor: Int32
    private let state = Mutex(State())
    /// The `new-tab` lines so far, in the order they arrived, and the request ids of those answered so far.
    var newTabs: [NewTab] { state.withLock { $0.lines } }
    var answered: [UInt64] { state.withLock { $0.answered } }

    init() throws {
        path = FileManager.default.temporaryDirectory.appendingPathComponent("new-tabs-\(UUID().uuidString.prefix(8)).sock").path
        descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let path = path
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: path.utf8)
            buffer[path.utf8.count] = 0
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, listen(descriptor, 4) == 0 else { throw POSIXError(.EADDRINUSE) }
        Thread.detachNewThread { [self] in
            while true {
                let client = accept(descriptor, nil, nil)
                guard client >= 0 else { return }
                var on: Int32 = 1 // a reply to a client that left fails; it raises no SIGPIPE
                setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                Thread.detachNewThread { self.serve(client) }
            }
        }
    }

    /// Answers the held `new-tab` that names `terminal`, once: `ok` with the surface made for it and its terminal id
    /// (`SurfaceCreated`), or, with `error`, the daemon's refusal `{"id": N, "ok": false, "error": TEXT}`.
    func answer(_ terminal: TerminalID, refusing error: String? = nil) {
        let held = state.withLock { state -> NewTab? in
            guard let line = state.lines.first(where: { $0.terminal == terminal.rawValue }), !state.answered.contains(line.id) else { return nil }
            state.answered.append(line.id)
            return line
        }
        guard let held else { return }
        if let error { return Self.write(["id": held.id, "ok": false, "error": error], to: held.client) }
        let data: [String: Any] = ["surface": held.surface, "terminal_id": held.terminal]
        Self.write(["id": held.id, "ok": true, "data": data], to: held.client)
    }

    private static func write(_ object: [String: Any], to client: Int32) {
        guard var line = try? JSONSerialization.data(withJSONObject: object) else { return }
        line.append(0x0A)
        _ = line.withUnsafeBytes { send(client, $0.baseAddress, $0.count, 0) }
    }

    private func serve(_ client: Int32) {
        defer { close(client) }
        let identity: [String: Any] = ["app": "cmux-tui", "protocol": 12, "generation": "new-tabs-in-flight", "capabilities": ["terminal-placement-env-v1"]]
        var buffer = Data(), chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = recv(client, &chunk, chunk.count, 0)
            guard count > 0 else { return }
            buffer += Data(chunk[0..<count])
            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[buffer.startIndex..<newline])
                buffer.removeSubrange(buffer.startIndex...newline)
                guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                      let id = (object["id"] as? NSNumber)?.uint64Value else { continue }
                let cmd = object["cmd"] as? String ?? ""
                guard cmd == "new-tab" else {
                    let data: [String: Any] = cmd == "identify" ? identity : [:]
                    Self.write(["id": id, "ok": true, "data": data], to: client)
                    continue
                }
                // Held: `answer` sends its reply. The surface counts up in arrival order, as a daemon's does.
                let terminal = object["terminal_id"] as? String ?? ""
                state.withLock { state in
                    let surface = UInt64(101 + state.lines.count)
                    state.lines.append(NewTab(id: id, terminal: terminal, surface: surface, client: client))
                }
            }
        }
    }

    func stop() {
        shutdown(descriptor, SHUT_RDWR)
        close(descriptor)
        unlink(path)
    }
}
