import CmuxMobileTransport
import Foundation
import Observation
import Synchronization
import Testing
@testable import CmuxMobileLive

@MainActor
@Suite struct WorkspaceSyncReplayTests {
    /// Test both the setup list and the follow-up refresh used to load sidebar
    /// arrangement. Each reply has older title/add events before it and a newer
    /// title immediately after it, in a single channel read.
    @Test(arguments: [1, 2])
    func replayedAddsAreIdempotentAndLatestTitleWins(_ snapshotRequest: Int) async throws {
        let channel = ReplayDaemonChannel(replayOnRequest: snapshotRequest)
        defer { channel.finish() }
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        let (updates, continuation) = AsyncStream<DaemonTree>.makeStream()
        defer { continuation.finish() }
        var published: [DaemonTree] = []
        sync.onTree = { tree in published.append(tree); continuation.yield(tree) }
        sync.onRows = { tree, _, _ in published.append(tree); continuation.yield(tree) }

        await sync.bind(channel, macID: "mac", owner: MockMacLink())
        let result = try await replayTree(updates) { tree in
            tree.workspaces.first?.tabs.first?.title == "after-snapshot"
        }
        #expect(result.workspaces.first?.tabs.map(\.id) == ["s1", "s2"])
        #expect(result.workspaces.first?.tabs.last?.title == "snapshot-tab")
        // Reply receipt is not a server snapshot watermark. Replaying an
        // earlier title temporarily is allowed; a replayed add must never
        // duplicate a tab or overwrite the entity held by the snapshot.
        #expect(published.allSatisfy { $0.workspaces.first?.tabs.count == 2 })
        #expect(published.allSatisfy { $0.workspaces.first?.tabs.last?.title == "snapshot-tab" })
        #expect(channel.listWorkspaceRequests >= snapshotRequest)
        await sync.unbind()
    }

    /// The daemon can capture a snapshot, then send a newer title event
    /// before the older reply reaches the wire. No later event repairs it.
    @Test(arguments: [1, 3])
    func titleReceivedBeforeOlderReplySurvivesSnapshotCaptureRace(_ request: Int) async throws {
        let channel = ReplayDaemonChannel(captureRaceOnRequest: request)
        defer { channel.finish() }
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        let (ready, readyContinuation) = AsyncStream<DaemonTree>.makeStream()
        let (rows, rowsContinuation) = AsyncStream<DaemonTree>.makeStream()
        defer { readyContinuation.finish(); rowsContinuation.finish() }
        var fullPublications = 0
        var capturedSnapshotPublished = false
        sync.onTree = { tree in
            fullPublications += 1
            if fullPublications == 2 { readyContinuation.yield(tree) }
            if channel.listWorkspaceRequests >= request,
               tree.workspaces.first?.tabs.first?.title == "snapshot-title" {
                capturedSnapshotPublished = true
            }
            // Initial setup legitimately follows with an arrangement list
            // whose newer capture can already contain the title.
            if request == 1, tree.workspaces.first?.tabs.first?.title == "newer-than-capture" {
                rowsContinuation.yield(tree)
            }
        }
        sync.onRows = { tree, _, _ in
            if tree.workspaces.first?.tabs.first?.title == "newer-than-capture" {
                #expect(capturedSnapshotPublished)
                rowsContinuation.yield(tree)
            }
        }
        await sync.bind(channel, macID: "mac", owner: MockMacLink())
        if request == 3 {
            _ = try await replayTree(ready) { _ in true }
            await sync.refresh()
        }
        let restored = try await replayTree(rows) { _ in true }
        #expect(restored.workspaces.first?.tabs.first?.title == "newer-than-capture")
        #expect(restored.workspaces.first?.tabs.map(\.id) == ["s1", "s2"])
        // For the explicit refresh only onRows satisfies the barrier; no
        // follow-up list can conceal a dropped event.
        await sync.unbind()
    }

    /// Both changes must go through the full consumer callback: it invalidates
    /// stale agent bindings and reconciles the Feed's retained unread markers.
    @Test(arguments: ["agent-binding", "notification-marker"])
    func tabChangedUsesFullTreeConsumer(_ change: String) async throws {
        let initial = #"{"ok":true,"data":{"workspace_revision":1,"registry_id":"r","workspaces":[{"id":1,"key":"one","name":"One","screens":[{"id":1,"panes":[{"id":1,"tabs":[{"surface":1,"kind":"conversation","title":"Chat","conversation":{"agent_session":{"session":"old-session","harness":"codex"}}},{"surface":2,"kind":"pty","title":"Shell","notification":{"notification":9,"unread":true}}]}]}]}]}}"#
        let channel = ReplayDaemonChannel(snapshotBody: initial)
        defer { channel.finish() }
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        let (ready, readyContinuation) = AsyncStream<DaemonTree>.makeStream()
        let (updates, updateContinuation) = AsyncStream<DaemonTree>.makeStream()
        defer { readyContinuation.finish(); updateContinuation.finish() }
        var fullPublications = 0
        var rowPublications = 0
        sync.onTree = { tree in
            fullPublications += 1
            if fullPublications == 2 { readyContinuation.yield(tree) }
            if fullPublications > 2 { updateContinuation.yield(tree) }
        }
        sync.onRows = { tree, _, _ in rowPublications += 1; updateContinuation.yield(tree) }
        await sync.bind(channel, macID: "mac", owner: MockMacLink())
        _ = try await replayTree(ready) { _ in true }

        if change == "agent-binding" {
            channel.emit(#"{"event":"tab-changed","workspace":1,"screen":1,"pane":1,"surface":1,"entity":{"surface":1,"kind":"conversation","title":"Chat","conversation":{"agent_session":{"session":"new-session","harness":"codex"}}}}"#)
        } else {
            channel.emit(#"{"event":"tab-changed","workspace":1,"screen":1,"pane":1,"surface":2,"entity":{"surface":2,"kind":"pty","title":"Shell","notification":{"notification":9,"unread":false}}}"#)
        }
        let updated = try await replayTree(updates) { tree in
            change == "agent-binding" ? tree.agentTabs["s1"]?.session == "new-session"
                : tree.notificationMarkers[2]?.unread == false
        }
        #expect(fullPublications == 3)
        #expect(rowPublications == 0)
        #expect(channel.listWorkspaceRequests == 2)
        if change == "agent-binding" { #expect(updated.agentTabs["s1"]?.session == "new-session") }
        else { #expect(updated.notificationMarkers[2]?.unread == false) }
        await sync.unbind()
    }

    @Test func coarseEventBurstsCoalesceWithoutStarvingAgentUpdates() async throws {
        let (held, heldContinuation) = AsyncStream<Bool>.makeStream()
        let channel = ReplayDaemonChannel(holdSnapshotRequest: 3, onSnapshotHeld: { heldContinuation.yield(true) })
        defer { heldContinuation.finish(); channel.finish() }
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        let (ready, readyContinuation) = AsyncStream<DaemonTree>.makeStream()
        let (agents, agentsContinuation) = AsyncStream<DaemonTree>.makeStream()
        let (settled, settledContinuation) = AsyncStream<DaemonTree>.makeStream()
        defer { readyContinuation.finish(); agentsContinuation.finish(); settledContinuation.finish() }
        var fullPublications = 0
        var agentFirstSeenAtPublication: Int?
        sync.onTree = { tree in
            fullPublications += 1
            if fullPublications == 2 { readyContinuation.yield(tree) }
            if fullPublications == 4 {
                channel.emit(#"{"event":"title-changed","surface":1,"title":"bursts-settled"}"#)
            }
        }
        sync.onRows = { tree, _, agentChanged in
            if agentChanged, tree.workspaces.first?.tabs.first?.agentStatus == .working {
                if agentFirstSeenAtPublication == nil { agentFirstSeenAtPublication = fullPublications }
                agentsContinuation.yield(tree)
            }
            if tree.workspaces.first?.tabs.first?.title == "bursts-settled" { settledContinuation.yield(tree) }
        }
        await sync.bind(channel, macID: "mac", owner: MockMacLink())
        _ = try await replayTree(ready) { _ in true }
        let personalBefore = channel.listPersonalRequests
        let layoutBefore = channel.sidebarLayoutRequests
        let coarse = #"{"event":"tab-changed","workspace":1,"screen":1,"pane":1,"surface":1}"#
        let agent = #"{"event":"agent-changed","surface":1,"state":"working","agent":"codex"}"#
        channel.emitBatch(Array(repeating: coarse, count: 64) + [agent])
        _ = try await replayValue(held) { $0 }
        // A second burst lands after the first recovery request has begun;
        // its changes legitimately require one further recovery snapshot.
        channel.emitBatch(Array(repeating: coarse, count: 64))
        channel.releaseHeldSnapshot()
        _ = try await replayTree(agents) { _ in true }
        _ = try await replayTree(settled) { _ in true }
        #expect((agentFirstSeenAtPublication ?? Int.max) <= 3)
        #expect(fullPublications == 4)
        #expect(channel.listWorkspaceRequests == 4)
        #expect(channel.listPersonalRequests - personalBefore <= 2)
        #expect(channel.sidebarLayoutRequests - layoutBefore <= 2)
        await sync.unbind()
    }

    @Test func notificationRefreshesOnceWithoutReloadingArrangement() async throws {
        let initial = #"{"ok":true,"data":{"workspace_revision":1,"registry_id":"r","workspaces":[{"id":1,"key":"one","name":"One","screens":[{"id":1,"panes":[{"id":1,"tabs":[{"surface":1,"kind":"pty","title":"Shell","notification":{"notification":9,"unread":false}}]}]}]}]}}"#
        let channel = ReplayDaemonChannel(snapshotBody: initial)
        defer { channel.finish() }
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        let (ready, readyContinuation) = AsyncStream<DaemonTree>.makeStream()
        let (settled, settledContinuation) = AsyncStream<DaemonTree>.makeStream()
        defer { readyContinuation.finish(); settledContinuation.finish() }
        var fullPublications = 0
        var notifications = 0
        sync.onNotification = { _ in notifications += 1 }
        sync.onTree = { tree in
            fullPublications += 1
            if fullPublications == 2 { readyContinuation.yield(tree) }
            if fullPublications == 3 {
                // The row callback is an event-queue barrier after the refresh
                // has published and released its task. It catches a second
                // queued refresh without relying on a sleep to let it run.
                channel.emit(#"{"event":"title-changed","surface":1,"title":"notification-settled"}"#)
            }
        }
        sync.onRows = { tree, _, _ in settledContinuation.yield(tree) }
        await sync.bind(channel, macID: "mac", owner: MockMacLink())
        let baseline = try await replayTree(ready) { _ in true }
        #expect(baseline.notificationMarkers[1]?.unread == false)
        #expect(channel.listWorkspaceRequests == 2)
        let personalBefore = channel.listPersonalRequests
        let layoutBefore = channel.sidebarLayoutRequests
        #expect(personalBefore == 1)
        #expect(layoutBefore == 1)

        channel.replaceSnapshot(initial.replacingOccurrences(of: "\"unread\":false", with: "\"unread\":true"))
        channel.emit(#"{"event":"notification","notification":9,"surface":1,"source":"agent","preview":"Done"}"#)
        let updated = try await replayTree(settled) { tree in
            tree.workspaces.first?.tabs.first?.title == "notification-settled"
        }
        #expect(updated.notificationMarkers[1]?.unread == true)
        #expect(notifications == 1)
        #expect(fullPublications == 3)
        #expect(channel.listWorkspaceRequests == 3)
        #expect(channel.listPersonalRequests == personalBefore)
        #expect(channel.sidebarLayoutRequests == layoutBefore)
        await sync.unbind()
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["identify", "list-agents", "list-workspaces"])
    func unansweredSetupClosesReaderAndAllowsRetry(command: String) async throws {
        let channel = ReplayDaemonChannel(dropCommand: command)
        defer { channel.finish() }
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        let prepared = await WorkspaceSync.prepare(channel, deviceID: "test", deviceName: "iPhone",
                                                   authorizationTimeout: .zero, replyTimeout: .milliseconds(50))
        await sync.bind(prepared, macID: "mac", owner: MockMacLink())
        #expect(sync.daemon == nil)
        #expect(channel.isClosed)
        #expect(sync.tree == nil)
        #expect(sync.lastError != nil)

        let retry = ReplayDaemonChannel()
        defer { retry.finish() }
        await sync.bind(retry, macID: "mac", owner: MockMacLink())
        #expect(sync.tree?.workspaces.first?.id == "one")
        #expect(sync.daemon != nil)
        #expect(sync.lastError == nil)
        await sync.unbind()
        #expect(retry.isClosed)
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellingSetupClosesItsReader() async throws {
        let (held, continuation) = AsyncStream<Void>.makeStream()
        defer { continuation.finish() }
        let channel = ReplayDaemonChannel(holdSnapshotRequest: 1, onSnapshotHeld: { continuation.yield(()) })
        defer { channel.finish() }
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        let prepared = await WorkspaceSync.prepare(channel, deviceID: "test", deviceName: "iPhone")
        let (started, start) = AsyncStream<Void>.makeStream()
        defer { start.finish() }
        let binding = Task {
            start.yield(())
            await sync.bind(prepared, macID: "mac", owner: MockMacLink())
        }
        var startedIterator = started.makeAsyncIterator()
        _ = await startedIterator.next()
        var iterator = held.makeAsyncIterator()
        _ = await iterator.next()
        binding.cancel()
        await binding.value
        #expect(sync.daemon == nil)
        #expect(channel.isClosed)
        #expect(sync.tree == nil)
    }

    /// Review M1 of #66704: the edit rights (`canManage`, and the tab, pane, screen and group rights
    /// on it) read `isBound`, which turns true when a bound line's setup answers. A page that read
    /// them while the setup was out redraws when it answers. Before, the setup state was ignored by
    /// observation and the channel was already set, so a page that read only the rights (panes,
    /// screens, tab groups, tab order) stayed read-only after every redial until something else it
    /// read changed (the link's next RTT, about 10 s; never on a link that reports none).
    @Test(.timeLimit(.minutes(1))) func editRightsRedrawWhenTheSetupAnswers() async throws {
        let mac = "mac-rights-\(UUID().uuidString.prefix(8).lowercased())"
        let controller = LinkController(transport: .wireGuard, dialer: MockDialer(fail: false), accessToken: { _ in "t" })
        controller.endpoint = { LinkEndpoint(baseURL: URL(string: "https://x")!, teamID: "t", deviceID: "d", macDeviceID: $0) }
        controller.send(.target(LinkMachine.Target(macID: mac, name: "Mac", isOnline: true)))
        for _ in 0..<200 where !controller.phase.isConnected { await Task.yield() }
        try #require(controller.phase.isConnected)
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        let backend = LiveWorkspaceCreationBackend(sync: sync, link: controller)

        // The line binds; its setup's list is held, so the line is bound and setting up.
        let (listed, listedContinuation) = AsyncStream<Void>.makeStream()
        defer { listedContinuation.finish() }
        let line = ReplayDaemonChannel(holdSnapshotRequest: 1, onSnapshotHeld: { listedContinuation.yield(()) })
        defer { line.finish() }
        let prepared = await WorkspaceSync.prepare(line, deviceID: "test", deviceName: "iPhone")
        let binding = Task { await sync.bind(prepared, macID: mac, owner: MockMacLink()) }
        _ = try await replayValue(listed) { _ in true }
        for _ in 0..<200 where !(sync.daemon != nil && !sync.isBound) { await Task.yield() }
        try #require(sync.daemon != nil && !sync.isBound)
        #expect(!backend.canManage(on: mac), "edits went to a setup the Mac had not answered")

        // A page reads the rights now, as a view's body does.
        let redrawn = Mutex(false)
        let before = withObservationTracking {
            backend.canManage(on: mac)
        } onChange: {
            redrawn.withLock { $0 = true }
        }
        #expect(!before)

        line.releaseHeldSnapshot()
        await binding.value
        #expect(sync.isBound)
        #expect(backend.canManage(on: mac))
        #expect(redrawn.withLock { $0 }, "the setup answered and a page that read the edit rights was not told")
        await sync.unbind()
    }

    /// A drain that resubscribes (the Mac's event stream overflowed) asks the terminals to read
    /// their screens again (`onTerminalOutput(nil)`), but only on the line that holds the rows: a
    /// line that went while its `subscribe` answer was on its way asks nothing. The test opens the
    /// gate from a task of its own, as a line's cancellation must not let the held step go early.
    @Test(.timeLimit(.minutes(1)))
    func aResubscribeAnsweredAfterTheLineWentAsksNoTerminalToReadAgain() async throws {
        let mac = "mac-resubscribe-\(UUID().uuidString)"
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        var reads = 0
        sync.onTerminalOutput = { if $0 == nil { reads += 1 } }
        let line = ReplayDaemonChannel()
        defer { line.finish() }
        let prepared = await WorkspaceSync.prepare(line, deviceID: "test", deviceName: "iPhone")
        await sync.bind(prepared, macID: mac, owner: MockMacLink())
        await sync.waitForUpdates()

        // On its own line, a resubscribe asks once.
        var settled = reads
        sync.handle(.resubscribe)
        await sync.waitForUpdates()
        #expect(reads == settled + 1, "a resubscribe on its own line asked no terminal to read again")

        // The line goes while the answer is on its way.
        let (held, heldContinuation) = AsyncStream<Void>.makeStream()
        let (gate, gateContinuation) = AsyncStream<Void>.makeStream()
        defer {
            heldContinuation.finish()
            gateContinuation.finish()
        }
        let opened = Task { for await _ in gate { break } }
        sync.onResumed = { step in
            guard step == .resubscribed else { return }
            heldContinuation.yield(())
            await opened.value
        }
        settled = reads
        sync.handle(.resubscribe)
        _ = try await replayValue(held) { _ in true }
        await sync.unbind()
        gateContinuation.finish()
        await sync.waitForUpdates()
        #expect(reads == settled, "the drain of a line that went asked the terminals to read again")
    }

    /// A list asked for while a drain runs waits for it (`startRefresh`). When the line goes in
    /// that wait and the next line asks its own list again (`dirty`) while its list is on its way,
    /// the list that resumes for the line that went clears nothing: the next line lists again.
    @Test(.timeLimit(.minutes(1)))
    func aListThatWaitedAcrossARedialLeavesTheNewLinesListAgain() async throws {
        let mac = "mac-list-waited-\(UUID().uuidString)"
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        let lineA = ReplayDaemonChannel()
        defer { lineA.finish() }
        let preparedA = await WorkspaceSync.prepare(lineA, deviceID: "test", deviceName: "iPhone")
        await sync.bind(preparedA, macID: mac, owner: MockMacLink())
        // The bind's own follow-up list (the Mac's order and pins) starts in a task of its own.
        for _ in 0..<1000 where lineA.listWorkspaceRequests < 2 { await Task.yield() }
        await sync.waitForUpdates()

        // Line A's list waits for the drain before it, and is held as it resumes.
        let (held, heldContinuation) = AsyncStream<Void>.makeStream()
        let (gate, gateContinuation) = AsyncStream<Void>.makeStream()
        let (listedB, listedBContinuation) = AsyncStream<Void>.makeStream()
        let (asked, askedContinuation) = AsyncStream<Void>.makeStream()
        defer {
            heldContinuation.finish()
            gateContinuation.finish()
            listedBContinuation.finish()
            askedContinuation.finish()
        }
        // Opened from a task of its own: binding line B cancels A's list, which must stay held.
        let opened = Task { for await _ in gate { break } }
        var armed = true
        sync.onResumed = { step in
            guard armed, step == .listWaited else { return }
            armed = false
            heldContinuation.yield(())
            await opened.value
        }
        let refreshingA = Task { await sync.refresh() }
        _ = try await replayValue(held) { _ in true }

        // Line B binds; its setup lists (1), and the list its bind starts (2) is held.
        let lineB = ReplayDaemonChannel(holdSnapshotRequest: 2, onSnapshotHeld: { listedBContinuation.yield(()) })
        defer { lineB.finish() }
        let preparedB = await WorkspaceSync.prepare(lineB, deviceID: "test", deviceName: "iPhone")
        await sync.bind(preparedB, macID: mac, owner: MockMacLink())
        _ = try await replayValue(listedB) { _ in true }

        // B asks its list again. `refresh()` marks it before its first suspension, and nothing
        // suspends between the signal and that call, so the mark is set when the test resumes.
        let asking = Task {
            askedContinuation.yield(())
            await sync.refresh()
        }
        _ = try await replayValue(asked) { _ in true }

        // A's list resumes, after B asked.
        gateContinuation.finish()
        await refreshingA.value

        // B's list answers: B lists again, as it asked.
        lineB.releaseHeldSnapshot()
        await asking.value
        await sync.waitForUpdates()
        #expect(lineB.listWorkspaceRequests == 3, "the list of the line that went cleared the new line's list-again")
        #expect(lineA.listWorkspaceRequests == 2, "the line that went listed after the redial")
        await sync.unbind()
    }

    @Test(.timeLimit(.minutes(1)))
    func replacingPendingSetupClosesOnlyTheOldReader() async throws {
        let (held, continuation) = AsyncStream<Void>.makeStream()
        defer { continuation.finish() }
        let old = ReplayDaemonChannel(holdSnapshotRequest: 1, onSnapshotHeld: { continuation.yield(()) })
        defer { old.finish() }
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        let prepared = await WorkspaceSync.prepare(old, deviceID: "test", deviceName: "iPhone")
        let (started, start) = AsyncStream<Void>.makeStream()
        defer { start.finish() }
        let binding = Task {
            start.yield(())
            await sync.bind(prepared, macID: "old", owner: MockMacLink())
        }
        var startedIterator = started.makeAsyncIterator()
        _ = await startedIterator.next()
        var iterator = held.makeAsyncIterator()
        _ = await iterator.next()
        let current = ReplayDaemonChannel()
        defer { current.finish() }
        await sync.bind(current, macID: "current", owner: MockMacLink())
        await binding.value
        #expect(old.isClosed)
        #expect(!current.isClosed)
        #expect(sync.macID == "current")
        #expect(sync.tree?.workspaces.first?.id == "one")
        #expect(sync.lastError == nil)
        await sync.unbind()
    }

    @Test func setupFailureRecoversOnWorkspaceAddedWithoutAnotherBind() async throws {
        let channel = ReplayDaemonChannel(failIdentify: true)
        defer { channel.finish() }
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        let (updates, continuation) = AsyncStream<DaemonTree>.makeStream()
        defer { continuation.finish() }
        sync.onTree = { continuation.yield($0) }
        sync.onRows = { tree, _, _ in continuation.yield(tree) }
        await sync.bind(channel, macID: "mac", owner: MockMacLink())
        #expect(sync.tree == nil)
        #expect(sync.lastError != nil)
        #expect(!channel.isClosed, "a server rejection keeps the subscribed channel available for recovery")

        // A complete delta must trigger baseline recovery rather than silently
        // constructing a partial tree after the setup failed.
        channel.emit(#"{"event":"workspace-added","workspace":9,"workspace_revision":2,"registry_id":"r","entity":{"id":9,"key":"new","name":"New","screens":[]}}"#)
        let recovered = try await replayTree(updates) { tree in tree.workspaces.first?.id == "one" }
        #expect(recovered.workspaces.first?.tabs.first?.title == "snapshot-title")
        #expect(channel.listWorkspaceRequests == 2)
        #expect(sync.lastError == nil)
        await sync.unbind()
    }
}

private enum ReplayWaitError: Error { case timedOut, streamEnded }

/// How long a replay wait may take before it counts as a hang (`replayValue`).
private let replayHangGuard: Duration = .seconds(30)

/// Event-driven wait with a real deadline. Cancellation ends the stream
/// iterator, so a failure cannot leave a continuation or polling task alive.
/// The deadline only catches a hang: the tests check request and publication
/// counts, not time. A loaded macOS runner took more than 5 s for one wait
/// (2026-11-06), so the guard is generous.
private func replayTree(_ updates: AsyncStream<DaemonTree>,
                        matching predicate: @escaping @Sendable (DaemonTree) -> Bool) async throws -> DaemonTree {
    try await replayValue(updates, matching: predicate)
}

private func replayValue<Value: Sendable>(_ updates: AsyncStream<Value>,
                                         matching predicate: @escaping @Sendable (Value) -> Bool) async throws -> Value {
    try await withThrowingTaskGroup(of: Value.self) { group in
        group.addTask {
            for await tree in updates where predicate(tree) { return tree }
            throw ReplayWaitError.streamEnded
        }
        group.addTask {
            try await Task.sleep(for: replayHangGuard)
            throw ReplayWaitError.timedOut
        }
        defer { group.cancelAll() }
        guard let tree = try await group.next() else { throw ReplayWaitError.streamEnded }
        return tree
    }
}

/// A daemon channel that frames every response with a newline and can place
/// events on either side of the exact list response in the same read chunk.
/// Mutable state is protected by the lock, including the request count.
private final class ReplayDaemonChannel: LinkChannel, @unchecked Sendable {
    let id: UInt32 = 1
    private let replayOnRequest: Int?
    private let captureRaceOnRequest: Int?
    private let holdSnapshotRequest: Int?
    private let onSnapshotHeld: (@Sendable () -> Void)?
    private var heldSnapshot: Data?
    private let failIdentify: Bool
    private let dropCommand: String?
    private var snapshotBody: String?
    private let lock = NSLock()
    private var inbox: [Data] = []
    private var waiter: CheckedContinuation<Data?, Never>?
    private var closed = false
    private var listCount = 0
    private var personalCount = 0
    private var layoutCount = 0
    var listWorkspaceRequests: Int { lock.withLock { listCount } }
    var listPersonalRequests: Int { lock.withLock { personalCount } }
    var sidebarLayoutRequests: Int { lock.withLock { layoutCount } }
    var isClosed: Bool { lock.withLock { closed } }

    func replaceSnapshot(_ body: String) { lock.withLock { snapshotBody = body } }

    init(replayOnRequest: Int? = nil, failIdentify: Bool = false, snapshotBody: String? = nil, captureRaceOnRequest: Int? = nil,
         holdSnapshotRequest: Int? = nil, onSnapshotHeld: (@Sendable () -> Void)? = nil, dropCommand: String? = nil) {
        self.replayOnRequest = replayOnRequest
        self.captureRaceOnRequest = captureRaceOnRequest
        self.holdSnapshotRequest = holdSnapshotRequest
        self.onSnapshotHeld = onSnapshotHeld
        self.failIdentify = failIdentify
        self.dropCommand = dropCommand
        self.snapshotBody = snapshotBody
    }

    func send(_ data: Data) async throws {
        for line in data.split(separator: 0x0A) {
            guard let request = try JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  let id = request["id"] as? String else { continue }
            if let operation = request["operation"] as? String {
                if operation == "sidebar_layout.get" { lock.withLock { layoutCount += 1 } }
                push(Self.withID(id, body: #"{"ok":true,"result":{}}"#))
                continue
            }
            guard let command = request["cmd"] as? String else { continue }
            if command == dropCommand { continue }
            if command == "list-personal" { lock.withLock { personalCount += 1 } }
            if command == "list-workspaces" {
                let number = lock.withLock { listCount += 1; return listCount }
                let title: String
                if let captureRaceOnRequest, number > captureRaceOnRequest {
                    title = "newer-than-capture"
                } else {
                    title = replayOnRequest.map { number > $0 ? "after-snapshot" : "snapshot-title" } ?? "snapshot-title"
                }
                let snapshot = lock.withLock { snapshotBody } ?? Self.snapshot(title: title)
                if number == holdSnapshotRequest {
                    lock.withLock { heldSnapshot = Self.withID(id, body: snapshot) }
                    onSnapshotHeld?()
                } else if number == captureRaceOnRequest {
                    var batch = Data((#"{"event":"title-changed","surface":1,"title":"newer-than-capture"}"# + "\n").utf8)
                    batch.append(Self.withID(id, body: snapshot))
                    push(batch)
                } else if number == replayOnRequest {
                    var batch = Data((#"{"event":"title-changed","surface":1,"title":"stale-title"}"# + "\n").utf8)
                    batch.append(Data((#"{"event":"tab-added","workspace":1,"screen":1,"pane":1,"surface":2,"index":1,"entity":{"surface":2,"kind":"pty","title":"stale-add"}}"# + "\n").utf8))
                    batch.append(Self.withID(id, body: snapshot))
                    batch.append(Data((#"{"event":"title-changed","surface":1,"title":"after-snapshot"}"# + "\n").utf8))
                    push(batch)
                } else {
                    push(Self.withID(id, body: snapshot))
                }
            } else if command == "identify" && failIdentify {
                push(Self.withID(id, body: #"{"ok":false,"error":"setup failed"}"#))
            } else if command == "list-agents" {
                push(Self.withID(id, body: #"{"ok":true,"data":{"agents":[]}}"#))
            } else {
                push(Self.withID(id, body: #"{"ok":true,"data":{}}"#))
            }
        }
    }

    func emit(_ line: String) { push(Data((line + "\n").utf8)) }

    func emitBatch(_ lines: [String]) { push(Data((lines.joined(separator: "\n") + "\n").utf8)) }

    func releaseHeldSnapshot() {
        let reply = lock.withLock { let reply = heldSnapshot; heldSnapshot = nil; return reply }
        if let reply { push(reply) }
    }

    func receive() async throws -> Data? {
        await withCheckedContinuation { continuation in
            lock.withLock {
                if !inbox.isEmpty { continuation.resume(returning: inbox.removeFirst()) }
                else if closed { continuation.resume(returning: nil) }
                else { waiter = continuation }
            }
        }
    }

    func close(code: String, reason: String) async { finish() }

    func finish() {
        lock.withLock {
            closed = true
            waiter?.resume(returning: nil)
            waiter = nil
        }
    }

    private func push(_ data: Data) {
        lock.withLock {
            guard !closed else { return }
            if let waiter {
                self.waiter = nil
                waiter.resume(returning: data)
            } else {
                inbox.append(data)
            }
        }
    }

    private static func snapshot(title: String) -> String {
        #"{"ok":true,"data":{"workspace_revision":1,"registry_id":"r","workspaces":[{"id":1,"key":"one","name":"One","screens":[{"id":1,"panes":[{"id":1,"tabs":[{"surface":1,"kind":"pty","title":"\#(title)"},{"surface":2,"kind":"pty","title":"snapshot-tab"}]}]}]}]}}"#
    }

    private static func withID(_ id: String, body: String) -> Data {
        Data(("{\"id\":\"\(id)\"," + String(body.dropFirst()) + "\n").utf8)
    }
}
