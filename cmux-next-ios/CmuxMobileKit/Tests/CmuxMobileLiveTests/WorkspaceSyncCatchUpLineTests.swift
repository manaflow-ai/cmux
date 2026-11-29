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
                                                    macID: mac, sendsKnown: true), macID: mac)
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
                                                    macID: mac, sendsKnown: true), macID: mac)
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
        let after = try await Self.firstTree(in: rows) { $0.workspaces.first?.tabs.first?.agentStatus == .working }
        #expect(after.workspaces.count == 5)
        #expect(after.workspaces.first?.tabs.first?.title == "b-title",
                "line B's title was dropped as covered by line A's catch-up")
        await sync.bind(nil, macID: mac)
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
                                                    macID: mac, sendsKnown: true), macID: mac)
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
        await sync.bind(nil, macID: mac)
    }

    // MARK: Harness

    /// The title of `surface`'s tab in `tree`.
    static func title(_ tree: DaemonTree?, surface: Int) -> String? {
        tree?.workspaces.lazy.flatMap(\.tabs).first { $0.id == "s\(surface)" }?.title
    }

    /// A `list-workspaces` answer with `workspaces` rows, as `KnownDaemonChannel` lists them.
    static func tree(workspaces: Int) -> Data {
        let rows = (0..<workspaces).map { index in
            #"{"id":\#(index + 1),"key":"ws\#(index)","name":"Workspace \#(index)","screens":[{"id":\#(index + 1),"active":true,"panes":[{"id":\#(index + 1),"tabs":[{"surface":\#(index + 1),"kind":"pty","title":"zsh \#(index)"}]}]}]}"#
        }.joined(separator: ",")
        return Data(#"{"ok":true,"data":{"registry_id":"r","generation":"g","workspace_revision":1,"pane_revision":1,"terminal_revision":1,"tree_revision":"boot.1","workspaces":[\#(rows)]}}"#.utf8)
    }

    enum WaitError: Error { case timedOut, streamEnded }

    /// The first published tree that matches. The deadline only catches a hang (a tree that
    /// comes returns at once); a loaded runner can take seconds for one wait, so it is generous.
    nonisolated static func firstTree(in trees: AsyncStream<DaemonTree>,
                                      where matches: @escaping @Sendable (DaemonTree) -> Bool) async throws -> DaemonTree {
        try await withThrowingTaskGroup(of: DaemonTree.self) { group in
            group.addTask {
                for await tree in trees where matches(tree) { return tree }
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
