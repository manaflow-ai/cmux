import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// A `catch-up` belongs to the line it started on. The foreground return both catches up and
/// redials, so its answer can come after a newer line has bound and listed. That answer is the
/// old line's: a whole tree older than the new line's list, and a `coveredThrough` counted on the
/// old line's wire, which on the new line's count would drop the events below it.
@MainActor
@Suite(.timeLimit(.minutes(1))) struct WorkspaceSyncCatchUpLineTests {
    /// The catch-up starts on line A (`catchUpStart`), a redial binds line B and lists B's tree,
    /// and A's answer comes in (whole or `unchanged`). It is not applied: B's five workspaces stay,
    /// and a title B sends afterwards still reaches its row.
    @Test(arguments: [false, true])
    func aCatchUpAnsweredAfterARedialLeavesTheNewLineAlone(unchanged: Bool) async throws {
        let mac = "mac-catch-up-\(UUID().uuidString)"
        defer { WorkspaceSync.noteHeld(nil, macID: mac) }
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        // Frames run at the next main-actor turn, as on a host without a display.
        sync.nextFrame = { work in Task { @MainActor in work() } }
        let (rows, rowsContinuation) = AsyncStream<DaemonTree>.makeStream()
        defer { rowsContinuation.finish() }
        sync.onTree = { rowsContinuation.yield($0) }
        sync.onRows = { tree, _, _ in rowsContinuation.yield(tree) }

        // Line A: three workspaces, and enough events that its wire position is well past where
        // line B's will be when B's title comes.
        let lineA = KnownDaemonChannel(workspaces: 3, advertisesKnown: true)
        defer { lineA.finish() }
        await sync.bind(await WorkspaceSync.prepare(lineA, deviceID: "test", deviceName: "iPhone",
                                                    macID: mac, sendsKnown: true), macID: mac, owner: nil)
        for n in 0..<40 { lineA.emit(#"{"event":"title-changed","surface":2,"title":"a-\#(n)"}"#) }
        // The list's answer comes after those events on A's wire: once it is in, A has read them.
        _ = try await sync.listNow()
        let start = try #require(await sync.catchUpStart(), "the catch-up did not start on line A")

        // The redial: line B, whose tree moved to five workspaces, binds and lists before A's
        // catch-up answer comes back.
        let lineB = KnownDaemonChannel(workspaces: 5, advertisesKnown: true)
        defer { lineB.finish() }
        lineB.bumpRevision()
        await sync.bind(await WorkspaceSync.prepare(lineB, deviceID: "test", deviceName: "iPhone",
                                                    macID: mac, sendsKnown: true), macID: mac, owner: nil)
        _ = try await sync.listNow()
        #expect(sync.tree?.workspaces.count == 5)

        // A's answer: its own tree (three workspaces), whole or `unchanged`.
        let applied = await sync.applyCatchUp(Self.tree(workspaces: 3), unchanged: unchanged,
                                              coveredThrough: start.coveredThrough, line: start.line)
        #expect(!applied, "line A's catch-up answer was applied on line B")
        #expect(sync.tree?.workspaces.count == 5, "line A's older tree replaced line B's list")

        // B's next title is past B's own list, so it reaches its row. The agent's change after it
        // is the barrier: no list covers an agent change, and events apply in order, so once it
        // shows, the title before it has been applied or dropped.
        lineB.emit(#"{"event":"title-changed","surface":1,"title":"b-title"}"#)
        lineB.emit(#"{"event":"agent-changed","surface":1,"state":"working","agent":"codex"}"#)
        let after = try await Self.first(in: rows) { $0.workspaces.first?.tabs.first?.agentStatus == .working }
        #expect(after.workspaces.count == 5)
        #expect(after.workspaces.first?.tabs.first?.title == "b-title",
                "line B's title was dropped as covered by line A's catch-up")
        await sync.bind(nil, macID: mac, owner: nil)
    }

    /// The positive control: a catch-up answered on the line it started on is applied. A whole
    /// answer replaces the tree (four workspaces where the line listed three); an `unchanged` one
    /// keeps the line's three. Either way the answer covers the line through `coveredThrough`: an
    /// event at that position, delivered late, is dropped as in the answer, and one past it shows.
    @Test(arguments: [false, true])
    func aCatchUpAnsweredOnItsOwnLineIsApplied(unchanged: Bool) async throws {
        let mac = "mac-catch-up-own-\(UUID().uuidString)"
        defer { WorkspaceSync.noteHeld(nil, macID: mac) }
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        // Frames run at the next main-actor turn, as on a host without a display.
        sync.nextFrame = { work in Task { @MainActor in work() } }
        let line = KnownDaemonChannel(workspaces: 3, advertisesKnown: true)
        defer { line.finish() }
        await sync.bind(await WorkspaceSync.prepare(line, deviceID: "test", deviceName: "iPhone",
                                                    macID: mac, sendsKnown: true), macID: mac, owner: nil)
        for n in 0..<5 { line.emit(#"{"event":"title-changed","surface":2,"title":"a-\#(n)"}"#) }
        _ = try await sync.listNow()
        let start = try #require(await sync.catchUpStart(), "the catch-up did not start")
        #expect(start.coveredThrough > 0)

        let applied = await sync.applyCatchUp(Self.tree(workspaces: unchanged ? 3 : 4), unchanged: unchanged,
                                              coveredThrough: start.coveredThrough, line: start.line)
        #expect(applied, "a catch-up on its own line was refused")
        #expect(sync.tree?.workspaces.count == (unchanged ? 3 : 4), "the answer's tree is not the one shown")

        // A title the answer covers, delivered after it (its read raced the answer), is dropped.
        sync.handle(.titleChanged(surface: 1, title: "covered"), sequence: start.coveredThrough)
        await sync.waitForUpdates()
        sync.flushPublication()
        #expect(Self.title(sync.tree, surface: 1) == "zsh 0", "an event the catch-up covers was applied over it")
        // One past what it covers shows.
        sync.handle(.titleChanged(surface: 1, title: "past"), sequence: start.coveredThrough + 1)
        await sync.waitForUpdates()
        sync.flushPublication()
        #expect(Self.title(sync.tree, surface: 1) == "past", "an event past the catch-up was dropped")
        await sync.bind(nil, macID: mac, owner: nil)
    }

    /// The line goes while A's catch-up is between its awaits, not only before its answer comes:
    /// as the catch-up reads where it starts (`named`), as its turn comes after the drain before
    /// it (`waited`), and as its projection call lands (`landed`). A redial binds line B, or the
    /// line goes with none after it (no client bound). The catch-up checks the line after each
    /// await, so nothing it does after the line went reaches the rows:
    /// - its start names line A, so the answer is refused;
    /// - the answer is not applied: B's rows stay B's, and with no line nothing is published;
    /// - its end leaves B's list in flight alone: B still lists, so no catch-up starts on B;
    /// - a projection B takes back holds what A wrote while A owned the line, and nothing after;
    /// - B's next title still reaches its row.
    /// A's whole answer is marked (four workspaces where A listed three, at the same revision), so
    /// the test sees whether it reached the rows or the projection B takes back.
    @Test(arguments: Race.all)
    func aRedialWhileACatchUpIsBetweenItsAwaitsLeavesTheNewLineAlone(_ race: Race) async throws {
        let mac = "mac-catch-up-mid-\(UUID().uuidString)"
        defer { WorkspaceSync.noteHeld(nil, macID: mac) }
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        // Frames run at the next main-actor turn, as on a host without a display.
        sync.nextFrame = { work in Task { @MainActor in work() } }
        let (rows, rowsContinuation) = AsyncStream<DaemonTree>.makeStream()
        defer { rowsContinuation.finish() }
        var published = 0
        sync.onTree = {
            published += 1
            rowsContinuation.yield($0)
        }
        sync.onRows = { tree, _, _ in
            published += 1
            rowsContinuation.yield(tree)
        }

        // Line A: three workspaces, and enough events that its wire position is well past where
        // line B's will be when B's title comes.
        let lineA = KnownDaemonChannel(workspaces: 3, advertisesKnown: true)
        defer { lineA.finish() }
        await sync.bind(await WorkspaceSync.prepare(lineA, deviceID: "test", deviceName: "iPhone",
                                                    macID: mac, sendsKnown: true), macID: mac, owner: nil)
        for n in 0..<40 { lineA.emit(#"{"event":"title-changed","surface":2,"title":"a-\#(n)"}"#) }
        _ = try await sync.listNow()

        // The catch-up stops at `race.at` until the test opens the gate.
        let (held, heldContinuation) = AsyncStream<Void>.makeStream()
        let (gate, gateContinuation) = AsyncStream<Void>.makeStream()
        defer {
            heldContinuation.finish()
            gateContinuation.finish()
        }
        sync.onCatchUp = { step in
            guard step == race.at else { return }
            heldContinuation.yield(())
            for await _ in gate { break }
        }

        // Line B: the Mac's tree as A left it (B's setup list answers `unchanged`), or moved to five.
        let takesBack = race.redial == .takesTheTreeBack
        let lineB = KnownDaemonChannel(workspaces: takesBack ? 3 : 5, advertisesKnown: true)
        defer { lineB.finish() }
        if !takesBack { lineB.bumpRevision() }
        let answer = Self.tree(workspaces: race.unchanged ? 3 : 4)
        let applied: Bool
        var listing: Task<Void, Never>?
        var publishedAfterTheLineWent = 0
        switch race.at {
        case .named:
            let starting = Task { await sync.catchUpStart() }
            _ = try await Self.first(in: held)
            if race.redial == .goesWithNoRedial {
                await sync.bind(nil, macID: mac, owner: nil)
                publishedAfterTheLineWent = published
            } else {
                await sync.bind(await WorkspaceSync.prepare(lineB, deviceID: "test", deviceName: "iPhone",
                                                            macID: mac, sendsKnown: true), macID: mac, owner: nil)
                _ = try await sync.listNow()
            }
            gateContinuation.finish()
            let start = try #require(await starting.value, "the catch-up did not start")
            applied = await sync.applyCatchUp(answer, unchanged: race.unchanged,
                                              coveredThrough: start.coveredThrough, line: start.line)
        case .waited, .landed:
            let start = try #require(await sync.catchUpStart(), "the catch-up did not start on line A")
            let applying = Task {
                await sync.applyCatchUp(answer, unchanged: race.unchanged,
                                        coveredThrough: start.coveredThrough, line: start.line)
            }
            _ = try await Self.first(in: held)
            if race.redial == .goesWithNoRedial {
                await sync.bind(nil, macID: mac, owner: nil)
                publishedAfterTheLineWent = published
                gateContinuation.finish()
            } else if takesBack {
                // B takes the projection back only once A's catch-up ends (`lineWork`): the catch-up
                // goes on as B is about to wait for it.
                sync.onTakingBack = { gateContinuation.finish() }
                await sync.bind(await WorkspaceSync.prepare(lineB, deviceID: "test", deviceName: "iPhone",
                                                            macID: mac, sendsKnown: true), macID: mac, owner: nil)
                // A redial that missed the held path never opened the gate: open it, so the test
                // fails below instead of hanging.
                gateContinuation.finish()
                #expect(lineB.wholeReplies == 0, "line B did not take the held projection back")
            } else {
                await sync.bind(await WorkspaceSync.prepare(lineB, deviceID: "test", deviceName: "iPhone",
                                                            macID: mac, sendsKnown: true), macID: mac, owner: nil)
                _ = try await sync.listNow()
                // B lists again, and that list is still out as A's catch-up goes on and ends.
                let (listHeld, listHeldContinuation) = AsyncStream<Void>.makeStream()
                lineB.holdNextList { listHeldContinuation.yield(()) }
                listing = Task { await sync.refresh() }
                _ = try await Self.first(in: listHeld)
                gateContinuation.finish()
            }
            applied = await applying.value
        }
        #expect(!applied, "line A's catch-up answer was applied after its line went")
        if race.redial == .goesWithNoRedial {
            // No line holds the rows: they stay as A left them, marked stale, and nothing is published.
            #expect(sync.daemon == nil)
            #expect(sync.isStale)
            #expect(sync.tree?.workspaces.count == 3, "the rows show \(sync.tree?.workspaces.count ?? 0) workspaces with no line bound")
            #expect(published == publishedAfterTheLineWent, "line A's catch-up published rows after its line went")
            return
        }
        if let listing {
            let stillListing = await sync.catchUpStart() == nil
            #expect(stillListing, "line A's catch-up, as it ended, dropped line B's list in flight")
            lineB.releaseList()
            await listing.value
        }
        // A whole answer reaches the projection B takes back only when it landed while A owned the line.
        let expected = takesBack ? (race.at == .landed && !race.unchanged ? 4 : 3) : 5
        #expect(sync.tree?.workspaces.count == expected, "line B shows \(sync.tree?.workspaces.count ?? 0) workspaces")

        // B's next title is past B's own list, so it reaches its row. The agent's change after it
        // is the barrier: no list covers an agent change, and events apply in order.
        _ = try await sync.listNow()
        lineB.emit(#"{"event":"title-changed","surface":1,"title":"b-title"}"#)
        lineB.emit(#"{"event":"agent-changed","surface":1,"state":"working","agent":"codex"}"#)
        let after = try await Self.first(in: rows) { $0.workspaces.first?.tabs.first?.agentStatus == .working }
        #expect(after.workspaces.count == expected)
        #expect(Self.title(after, surface: 1) == "b-title", "line B's title was dropped as covered by line A's catch-up")
        await sync.bind(nil, macID: mac, owner: nil)
    }

    /// A chat's ask comes while a catch-up waits for the drain before it (`waited`). No drain runs
    /// while a catch-up does, so the ask is still waiting to be mapped as the Mac goes, with no line
    /// after it. The line hands the ask on (`handOnAsks`) to the projection it left, and the chat's
    /// row shows the ask while the Mac is away. The catch-up goes on after the line went and writes
    /// nothing to that projection. Had it reset the projection with the roster that holds the ask,
    /// the hand-on would find no change and publish nothing, and the ask would never reach its row
    /// (review M2 on #68703: the `waited` check's case beyond a line that takes the tree back).
    @Test func anAskHandedOnWhileACatchUpWaitsReachesItsRow() async throws {
        let mac = "mac-catch-up-ask-\(UUID().uuidString)"
        defer { WorkspaceSync.noteHeld(nil, macID: mac) }
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        // Frames run at the next main-actor turn, as on a host without a display.
        sync.nextFrame = { work in Task { @MainActor in work() } }
        let (rows, rowsContinuation) = AsyncStream<DaemonTree>.makeStream()
        defer { rowsContinuation.finish() }
        sync.onTree = { rowsContinuation.yield($0) }
        sync.onRows = { tree, _, _ in rowsContinuation.yield(tree) }
        let line = KnownDaemonChannel(workspaces: 3, advertisesKnown: true, chat: true)
        defer { line.finish() }
        await sync.bind(await WorkspaceSync.prepare(line, deviceID: "test", deviceName: "iPhone",
                                                    macID: mac, sendsKnown: true), macID: mac, owner: nil)
        _ = try await sync.listNow()
        #expect(Self.chat(sync.tree)?.agentStatus != .waiting)
        let start = try #require(await sync.catchUpStart(), "the catch-up did not start")

        // The catch-up is held after its drain wait, and the hand-on as it is about to write.
        let (held, heldContinuation) = AsyncStream<String>.makeStream()
        let (catchUpGate, catchUpGateContinuation) = AsyncStream<Void>.makeStream()
        let (handOnGate, handOnGateContinuation) = AsyncStream<Void>.makeStream()
        defer {
            heldContinuation.finish()
            catchUpGateContinuation.finish()
            handOnGateContinuation.finish()
        }
        sync.onCatchUp = { step in
            guard step == .waited else { return }
            heldContinuation.yield("catch-up")
            for await _ in catchUpGate { break }
        }
        sync.onHandOn = { step in
            guard step == .checked else { return }
            heldContinuation.yield("hand-on")
            for await _ in handOnGate { break }
        }
        // A whole answer, marked (four workspaces where the line listed three).
        let applying = Task {
            await sync.applyCatchUp(Self.tree(workspaces: 4, chat: true), unchanged: false,
                                    coveredThrough: start.coveredThrough, line: start.line)
        }
        _ = try await Self.first(in: held) { $0 == "catch-up" }

        // The ask comes, and the Mac goes with no line after it: the line hands the ask on.
        sync.setPending(["sess-1": true])
        await sync.bind(nil, macID: mac, owner: nil)
        _ = try await Self.first(in: held) { $0 == "hand-on" }

        // The catch-up goes on, then the hand-on writes.
        catchUpGateContinuation.finish()
        let applied = await applying.value
        #expect(!applied, "the catch-up was applied after its line went")
        handOnGateContinuation.finish()
        let shown = try await Self.first(in: rows) { Self.chat($0)?.agentStatus == .waiting }
        #expect(shown.workspaces.count == 3, "the hand-on published the catch-up's tree")
    }

    /// The chat tab (surface 100) in `tree`.
    nonisolated static func chat(_ tree: DaemonTree?) -> WorkspaceTab? {
        tree?.workspaces.lazy.flatMap(\.tabs).first { $0.id == "s100" }
    }

    /// What follows line A while its catch-up is held.
    enum Redial: Sendable {
        /// No line: the Mac goes (`bind(nil)`) and no client is bound after it.
        case goesWithNoRedial
        /// The Mac's tree did not move: B's setup list answers `unchanged`, and B takes the held
        /// projection back once the line that went lands its last writes (`lineWork`).
        case takesTheTreeBack
        /// The Mac's tree moved (five workspaces): B reads its own tree, then lists again, and that
        /// list is still out as the catch-up goes on.
        case readsANewTree
    }

    /// Where the catch-up is held, how B comes up, and A's answer (whole or `unchanged`).
    struct Race: Sendable, CustomTestStringConvertible {
        var at: WorkspaceSync.CatchUpStep
        var redial: Redial
        var unchanged: Bool
        var testDescription: String { "\(at), \(redial), \(unchanged ? "unchanged" : "whole")" }

        static let all = [WorkspaceSync.CatchUpStep.named, .waited, .landed].flatMap { at in
            [Redial.takesTheTreeBack, .readsANewTree, .goesWithNoRedial].flatMap { redial in
                [false, true].map { Race(at: at, redial: redial, unchanged: $0) }
            }
        }
    }

    // MARK: Harness

    /// The title of `surface`'s tab in `tree`.
    static func title(_ tree: DaemonTree?, surface: Int) -> String? {
        tree?.workspaces.lazy.flatMap(\.tabs).first { $0.id == "s\(surface)" }?.title
    }

    /// A `list-workspaces` answer with `workspaces` rows, as `KnownDaemonChannel` lists them (with
    /// `chat`, its chat tab in the first workspace).
    static func tree(workspaces: Int, chat: Bool = false) -> Data {
        let rows = (0..<workspaces).map { index in
            let chatTab = chat && index == 0 ? "," + KnownDaemonChannel.chatTab : ""
            return #"{"id":\#(index + 1),"key":"ws\#(index)","name":"Workspace \#(index)","screens":[{"id":\#(index + 1),"active":true,"panes":[{"id":\#(index + 1),"tabs":[{"surface":\#(index + 1),"kind":"pty","title":"zsh \#(index)"}\#(chatTab)]}]}]}"#
        }.joined(separator: ",")
        return Data(#"{"ok":true,"data":{"registry_id":"r","generation":"g","workspace_revision":1,"pane_revision":1,"terminal_revision":1,"tree_revision":"boot.1","workspaces":[\#(rows)]}}"#.utf8)
    }

    enum WaitError: Error { case timedOut, streamEnded }

    /// The first element that matches (a published tree, a signal). The deadline only catches a
    /// hang (an element that comes returns at once); a loaded runner can take seconds for one
    /// wait, so it is generous.
    nonisolated static func first<Element: Sendable>(
        in stream: AsyncStream<Element>,
        where matches: @escaping @Sendable (Element) -> Bool = { _ in true }
    ) async throws -> Element {
        try await withThrowingTaskGroup(of: Element.self) { group in
            group.addTask {
                for await element in stream where matches(element) { return element }
                throw WaitError.streamEnded
            }
            group.addTask {
                try await Task.sleep(for: .seconds(30))
                throw WaitError.timedOut
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw WaitError.streamEnded }
            return first
        }
    }
}
