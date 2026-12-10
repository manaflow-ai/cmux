import CmuxMobileAgentChat
import CmuxMobileFeed
import CmuxMobileModel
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

    /// The setup's one write carries the Mac's order and pins (`list-personal`,
    /// `sidebar_layout.get`, `sidebar.get`): the first list is the settled one, read once.
    @Test(.timeLimit(.minutes(1))) func setupBatchCarriesArrangement() async throws {
        let channel = ReplayDaemonChannel()
        defer { channel.finish() }
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        let prepared = await WorkspaceSync.prepare(channel, deviceID: "test", deviceName: "iPhone")
        #expect(await prepared.replies.value.count == WorkspaceSync.setupCount + 3)
        #expect(channel.listPersonalRequests == 1)
        #expect(channel.sidebarLayoutRequests == 1)
        await sync.bind(prepared, macID: "mac", owner: MockMacLink())
        #expect(sync.tree?.workspaces.first?.id == "one")
        #expect(sync.lastError == nil)
        await sync.refresh()
        #expect(channel.listPersonalRequests == 1)
        #expect(channel.sidebarLayoutRequests == 1)
        await sync.unbind()
    }

    /// An arrangement read that never answers costs the order and pins only, never the list.
    @Test(.timeLimit(.minutes(1))) func unansweredArrangementKeepsTheList() async throws {
        let channel = ReplayDaemonChannel(dropCommand: "list-personal")
        defer { channel.finish() }
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        let prepared = await WorkspaceSync.prepare(channel, deviceID: "test", deviceName: "iPhone",
                                                   authorizationTimeout: .zero, replyTimeout: .milliseconds(50))
        await sync.bind(prepared, macID: "mac", owner: MockMacLink())
        #expect(sync.tree?.workspaces.first?.id == "one")
        #expect(sync.daemon != nil)
        #expect(!channel.isClosed)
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
        let channel = ReplayDaemonChannel(holdSnapshotRequests: [1], onSnapshotHeld: { continuation.yield(()) })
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

    @Test(.timeLimit(.minutes(1)))
    func replacingPendingSetupClosesOnlyTheOldReader() async throws {
        let (held, continuation) = AsyncStream<Void>.makeStream()
        defer { continuation.finish() }
        let old = ReplayDaemonChannel(holdSnapshotRequests: [1], onSnapshotHeld: { continuation.yield(()) })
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

    /// The link goes (an unbind) while a bind is still closing its old line: the line going moves
    /// the serial (`stopUpdates`), so that bind never sets up its channel and closes it, and the
    /// phone stays unbound. Its old channel's close is held until the unbind has run.
    @Test(.timeLimit(.minutes(1)))
    func anUnbindWhileABindClosesItsOldLineWins() async throws {
        let first = ReplayDaemonChannel()
        defer { first.finish() }
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        await sync.bind(first, macID: "mac", owner: MockMacLink())
        #expect(sync.daemon != nil)
        let (closing, closingContinuation) = AsyncStream<Void>.makeStream()
        let (release, releaseContinuation) = AsyncStream<Void>.makeStream()
        defer {
            closingContinuation.finish()
            releaseContinuation.finish()
        }
        first.holdClose {
            closingContinuation.yield(())
            for await _ in release { break }
        }
        let replaced = ReplayDaemonChannel()
        defer { replaced.finish() }
        let binding = Task { await sync.bind(replaced, macID: "mac", owner: MockMacLink()) }
        var closingIterator = closing.makeAsyncIterator()
        _ = await closingIterator.next()
        await sync.unbind()
        releaseContinuation.yield(())
        await binding.value
        #expect(first.isClosed)
        #expect(replaced.isClosed, "the replaced bind left its channel open")
        #expect(replaced.listWorkspaceRequests == 0, "the replaced bind set up its channel after the unbind")
        #expect(sync.daemon == nil, "the bind the unbind replaced bound its channel")
    }

    /// Review M1 of #66704: the edit rights (`canManage`, and the tab, pane, screen and group rights
    /// on it) read `isBound`, which turns true when a bound line's setup answers. A page that read
    /// them while the setup was out redraws when it answers. Before, the setup state was ignored by
    /// observation and the channel was already set, so a page that read only the rights (panes,
    /// screens, tab groups, tab order) stayed read-only after every redial until something else it
    /// read changed (the link's next RTT, about 10 s; never on a link that reports none).
    @Test(.timeLimit(.minutes(1))) func editRightsRedrawWhenTheSetupAnswers() async throws {
        let mac = "mac-rights-\(UUID().uuidString.prefix(8).lowercased())"
        defer { WorkspaceSync.noteHeld(nil, macID: mac) }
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
        let line = ReplayDaemonChannel(snapshotBody: ReplayDaemonChannel.snapshot(title: "line"), holdSnapshotRequests: [1],
                                       onSnapshotHeld: { listedContinuation.yield(()) })
        defer { line.finish() }
        let prepared = await WorkspaceSync.prepare(line, deviceID: "test", deviceName: "iPhone", macID: mac, sendsKnown: false)
        let binding = Task { await sync.bind(prepared, macID: mac, owner: MockMacLink()) }
        _ = try await replayValue(listed) { _ in true }
        for _ in 0..<200 where !(sync.daemon != nil && sync.isSettingUp) { await Task.yield() }
        try #require(sync.daemon != nil && sync.isSettingUp)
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
        #expect(!sync.isSettingUp)
        #expect(backend.canManage(on: mac))
        #expect(redrawn.withLock { $0 }, "the setup answered and a page that read the edit rights was not told")
        await sync.unbind()
    }

    /// A redial binds the next line while the line that went still has a list in hand: the list
    /// is answered and its tree is being read back for `noteHeld` (a hop to the projection actor),
    /// in the setup's first list or in a later `refresh()`. The new line's setup is still out.
    /// The line that went publishes nothing after the redial bound, and the new line is still
    /// setting up: a setup that cleared it would let a refresh or a drain run on the new line before
    /// its own setup answered. The new line's own list then shows.
    @Test(.timeLimit(.minutes(1)), arguments: [WorkspaceSync.HeldRead.setup, .refresh])
    func aRedialWhileAListIsReadBackLeavesTheNewLineAlone(_ at: WorkspaceSync.HeldRead) async throws {
        let mac = "mac-held-read-\(UUID().uuidString)"
        defer { WorkspaceSync.noteHeld(nil, macID: mac) }
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        // Each published tree, by its first tab's title.
        var published: [String] = []
        let title = { (tree: DaemonTree) in tree.workspaces.first?.tabs.first?.title ?? "" }
        sync.onTree = { published.append(title($0)) }
        sync.onRows = { tree, _, _ in published.append(title(tree)) }
        let (held, heldContinuation) = AsyncStream<Void>.makeStream()
        let (gate, gateContinuation) = AsyncStream<Void>.makeStream()
        let (going, goingContinuation) = AsyncStream<Void>.makeStream()
        let (listedB, listedBContinuation) = AsyncStream<Void>.makeStream()
        defer {
            heldContinuation.finish()
            gateContinuation.finish()
            goingContinuation.finish()
            listedBContinuation.finish()
        }
        // Holds the first read at `at` once armed (the setup's at once; a refresh's after the setup),
        // until the test opens the gate. The hold waits in a task of its own: B's bind cancels A's
        // refresh (`stopUpdates`), and a cancelled task's `for await` ends at once, so a hold in the
        // refresh's own task would let A's read land as B binds, before the test looks.
        let opened = Task { for await _ in gate { break } }
        var armed = at == .setup
        sync.onReadingHeld = { step in
            guard armed, step == at else { return }
            armed = false
            heldContinuation.yield(())
            await opened.value
        }

        // Line A. `sendsKnown: false`: the process-wide `setupSendsKnown` stays as other suites left it.
        let lineA = ReplayDaemonChannel(snapshotBody: ReplayDaemonChannel.snapshot(title: "line-a"))
        defer { lineA.finish() }
        let preparedA = await WorkspaceSync.prepare(lineA, deviceID: "test", deviceName: "iPhone", macID: mac, sendsKnown: false)
        let bindingA = Task { await sync.bind(preparedA, macID: mac, owner: MockMacLink()) }
        var listing: Task<Void, Never>?
        if at == .refresh {
            await bindingA.value
            _ = try await sync.listNow()
            lineA.replaceSnapshot(ReplayDaemonChannel.snapshot(title: "line-a-later"))
            armed = true
            listing = Task { _ = try? await sync.listNow() }
        }
        _ = try await replayValue(held) { _ in true }

        // Line B binds, and its setup's list is held: B holds the rows and is setting up.
        let lineB = ReplayDaemonChannel(snapshotBody: ReplayDaemonChannel.snapshot(title: "line-b"), holdSnapshotRequests: [1],
                                        onSnapshotHeld: { listedBContinuation.yield(()) })
        defer { lineB.finish() }
        let preparedB = await WorkspaceSync.prepare(lineB, deviceID: "test", deviceName: "iPhone", macID: mac, sendsKnown: false)
        sync.onLineGoing = { goingContinuation.yield(()) }
        let bindingB = Task { await sync.bind(preparedB, macID: mac, owner: MockMacLink()) }
        _ = try await replayValue(going) { _ in true }
        // B's setup list reaches the Mac from the prepared batch's own task, unordered against the
        // bind: wait for it, so the count below is 1 unless another list ran on B.
        _ = try await replayValue(listedB) { _ in true }
        #expect(sync.isSettingUp)
        let before = published

        // A's read lands only now, after B bound and B's setup list reached the Mac.
        gateContinuation.finish()
        await bindingA.value
        await listing?.value
        #expect(published == before, "the line that went published its list after the redial bound: \(published)")
        // By content too: A's list must never show, whenever it would have landed.
        #expect(!published.contains(at == .setup ? "line-a" : "line-a-later"), "the line that went published its list: \(published)")
        #expect(sync.isSettingUp, "the line that went ended the new line's setup")
        #expect(lineB.listWorkspaceRequests == 1, "a list ran on the new line before its setup answered")

        // B's setup answers: its own list shows, and B is set up.
        lineB.releaseHeldSnapshot()
        await bindingB.value
        #expect(published.last == "line-b")
        #expect(!sync.isSettingUp)
        await sync.unbind()
    }

    /// A drain that resubscribes (the Mac's event stream overflowed) asks the terminals to read
    /// their screens again (`onTerminalOutput(nil)`), but only on the line that holds the rows: a
    /// line that went while its `subscribe` answer was on its way asks nothing. The test opens the
    /// gate from a task of its own, as a line's cancellation must not let the held step go early.
    @Test(.timeLimit(.minutes(1)))
    func aResubscribeAnsweredAfterTheLineWentAsksNoTerminalToReadAgain() async throws {
        let mac = "mac-resubscribe-\(UUID().uuidString)"
        defer { WorkspaceSync.noteHeld(nil, macID: mac) }
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        var reads = 0
        sync.onTerminalOutput = { if $0 == nil { reads += 1 } }
        let line = ReplayDaemonChannel(snapshotBody: ReplayDaemonChannel.snapshot(title: "line-a"))
        defer { line.finish() }
        let prepared = await WorkspaceSync.prepare(line, deviceID: "test", deviceName: "iPhone", macID: mac, sendsKnown: false)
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
        defer { WorkspaceSync.noteHeld(nil, macID: mac) }
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        let lineA = ReplayDaemonChannel(snapshotBody: ReplayDaemonChannel.snapshot(title: "line-a"))
        defer { lineA.finish() }
        let preparedA = await WorkspaceSync.prepare(lineA, deviceID: "test", deviceName: "iPhone", macID: mac, sendsKnown: false)
        await sync.bind(preparedA, macID: mac, owner: MockMacLink())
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
        let lineB = ReplayDaemonChannel(snapshotBody: ReplayDaemonChannel.snapshot(title: "line-b"), holdSnapshotRequests: [2],
                                        onSnapshotHeld: { listedBContinuation.yield(()) })
        defer { lineB.finish() }
        let preparedB = await WorkspaceSync.prepare(lineB, deviceID: "test", deviceName: "iPhone", macID: mac, sendsKnown: false)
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

    /// A redial the Mac answers `unchanged` takes the projection back with the order and pins that
    /// link's setup read (`WorkspaceProjection.adopt` rearranges), so its first rows are in the
    /// Mac's order, not one list later. On a real Mac a move bumps `tree_revision`, so the window is
    /// narrower than "moved while away": `refresh()` reads the order (`loadArrangementIfStale`)
    /// before its list, so a move between the two, or an order read that failed, leaves the
    /// projection with the new revision and the old order. The test stands for that window: one
    /// revision, held with one order, and a redial whose setup reads the other.
    @Test(.timeLimit(.minutes(1)))
    func anUnchangedRedialShowsTheMacsNewOrder() async throws {
        let mac = "m-\(UUID().uuidString.prefix(8).lowercased())"
        defer { WorkspaceSync.noteHeld(nil, macID: mac) }
        let snapshot = #"{"ok":true,"data":{"workspace_revision":1,"registry_id":"r","tree_revision":"t1","workspaces":[{"id":1,"key":"one","name":"One","screens":[]},{"id":2,"key":"two","name":"Two","screens":[]}]}}"#
        let order = { (keys: [String]) in
            let rows = keys.enumerated().map { #"{"session_id":"r","workspace_key":"\#($1)","index":\#($0)}"# }
            return #"{"ok":true,"data":{"workspaces":["# + rows.joined(separator: ",") + "]}}"
        }
        let first = ReplayDaemonChannel(snapshotBody: snapshot, capabilities: [WorkspaceSync.knownCapability],
                                        unchangedRevision: "t1", personalBody: order(["one", "two"]))
        // The Mac moved Two to the top while the phone was away; its tree is still `t1`.
        let redial = ReplayDaemonChannel(snapshotBody: snapshot, capabilities: [WorkspaceSync.knownCapability],
                                         unchangedRevision: "t1", personalBody: order(["two", "one"]))
        defer {
            first.finish()
            redial.finish()
        }
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        var published: [DaemonTree] = []
        sync.onTree = { published.append($0) }
        // The rows as the sidebar places them (`sidebarIndex`), top first.
        let places = { (tree: DaemonTree?) in
            (tree?.workspaces ?? []).sorted { ($0.sidebarIndex ?? .max) < ($1.sidebarIndex ?? .max) }.map(\.id)
        }
        await sync.bind(await WorkspaceSync.prepare(first, deviceID: "test", deviceName: "iPhone", macID: mac,
                                                    sendsKnown: true), macID: mac, owner: MockMacLink())
        #expect(places(sync.tree) == ["one", "two"])
        let held = sync.projection
        let before = published.count
        await sync.bind(await WorkspaceSync.prepare(redial, deviceID: "test", deviceName: "iPhone", macID: mac,
                                                    sendsKnown: true), macID: mac, owner: MockMacLink())
        #expect(redial.listWorkspaceRequests == 0 && redial.unchangedLists >= 1,
                "the redial's list was not answered unchanged")
        #expect(sync.projection === held, "the redial did not take the projection back")
        let redialRows = try #require(published.dropFirst(before).first, "the redial published no tree")
        #expect(places(redialRows) == ["two", "one"], "the redial's first rows kept the order of the line that went")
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

func replayValue<Value: Sendable>(_ updates: AsyncStream<Value>,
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
final class ReplayDaemonChannel: LinkChannel, @unchecked Sendable {
    let id: UInt32 = 1
    private let replayOnRequest: Int?
    private let captureRaceOnRequest: Int?
    private let holdSnapshotRequests: Set<Int>
    private let onSnapshotHeld: (@Sendable () -> Void)?
    private var heldSnapshot: Data?
    private let failIdentify: Bool
    private let capabilities: [String]
    /// The ledger's rows (`list-notifications`), as `ask(surface:)` writes them.
    private let notifications: [String]
    private let dropCommand: String?
    /// The tree revision a list's `known` names to get `unchanged` (`list-workspaces-known-v1`).
    private let unchangedRevision: String?
    /// The `list-agents` reply (nil: no agents).
    private let agentsBody: String?
    /// The `list-personal` reply (nil: no personal order).
    private let personalBody: String?
    private var snapshotBody: String?
    private let lock = NSLock()
    private var inbox: [Data] = []
    private var waiter: CheckedContinuation<Data?, Never>?
    private var closed = false
    private var listCount = 0
    private var personalCount = 0
    private var layoutCount = 0
    var listWorkspaceRequests: Int { lock.withLock { listCount } }
    /// Lists answered `unchanged` (`unchangedRevision`), not counted in `listWorkspaceRequests`.
    private var unchangedCount = 0
    var unchangedLists: Int { lock.withLock { unchangedCount } }
    var listPersonalRequests: Int { lock.withLock { personalCount } }
    var sidebarLayoutRequests: Int { lock.withLock { layoutCount } }
    var isClosed: Bool { lock.withLock { closed } }

    func replaceSnapshot(_ body: String) { lock.withLock { snapshotBody = body } }

    init(replayOnRequest: Int? = nil, failIdentify: Bool = false, snapshotBody: String? = nil, captureRaceOnRequest: Int? = nil,
         holdSnapshotRequests: Set<Int> = [], onSnapshotHeld: (@Sendable () -> Void)? = nil, dropCommand: String? = nil,
         capabilities: [String] = [], notifications: [String] = [], unchangedRevision: String? = nil,
         agentsBody: String? = nil, personalBody: String? = nil) {
        self.replayOnRequest = replayOnRequest
        self.unchangedRevision = unchangedRevision
        self.agentsBody = agentsBody
        self.personalBody = personalBody
        self.captureRaceOnRequest = captureRaceOnRequest
        self.holdSnapshotRequests = holdSnapshotRequests
        self.onSnapshotHeld = onSnapshotHeld
        self.failIdentify = failIdentify
        self.capabilities = capabilities
        self.notifications = notifications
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
            if command == "list-workspaces", let unchangedRevision,
               (request["known"] as? [String: Any])?["tree_revision"] as? String == unchangedRevision {
                lock.withLock { unchangedCount += 1 }
                push(Self.withID(id, body: #"{"ok":true,"data":{"unchanged":true,"workspaces":[],"registry_id":"r","workspace_revision":1,"tree_revision":"\#(unchangedRevision)"}}"#))
            } else if command == "list-workspaces" {
                let number = lock.withLock { listCount += 1; return listCount }
                let title: String
                if let captureRaceOnRequest, number > captureRaceOnRequest {
                    title = "newer-than-capture"
                } else {
                    title = replayOnRequest.map { number > $0 ? "after-snapshot" : "snapshot-title" } ?? "snapshot-title"
                }
                let snapshot = lock.withLock { snapshotBody } ?? Self.snapshot(title: title)
                if holdSnapshotRequests.contains(number) {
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
            } else if command == "identify", !capabilities.isEmpty {
                let listed = capabilities.map { "\"\($0)\"" }.joined(separator: ",")
                push(Self.withID(id, body: #"{"ok":true,"data":{"capabilities":["# + listed + "]}}"))
            } else if command == "list-agents" {
                push(Self.withID(id, body: agentsBody ?? #"{"ok":true,"data":{"agents":[]}}"#))
            } else if command == "list-personal", let personalBody {
                push(Self.withID(id, body: personalBody))
            } else if command == "list-notifications" {
                push(Self.withID(id, body: #"{"ok":true,"data":{"notifications":["# + notifications.joined(separator: ",") + "]}}"))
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

    /// Runs as `close` starts, once, before the channel ends (tests hold a close there).
    private var onClose: (@Sendable () async -> Void)?

    func holdClose(_ hold: @escaping @Sendable () async -> Void) { lock.withLock { onClose = hold } }

    func close(code: String, reason: String) async {
        let hold = lock.withLock { () -> (@Sendable () async -> Void)? in
            defer { onClose = nil }
            return onClose
        }
        await hold?()
        finish()
    }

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

    /// A ledger row: Codex on `surface` waits for an approval in the terminal (a needs-input card,
    /// `term-m1-ntf_1` in the Feed; `TerminalFeed`'s ledger row format).
    fileprivate static func ask(surface: Int) -> String {
        #"{"id":"ntf_1","title":"Codex needs approval","subtitle":null,"body":"","level":"warning","terminal_id":"term_x","surface":\#(surface),"created_at_ms":1000000,"source":"agent","acknowledged":false}"#
    }

    static func snapshot(title: String) -> String {
        #"{"ok":true,"data":{"workspace_revision":1,"registry_id":"r","workspaces":[{"id":1,"key":"one","name":"One","screens":[{"id":1,"panes":[{"id":1,"tabs":[{"surface":1,"kind":"pty","title":"\#(title)"},{"surface":2,"kind":"pty","title":"snapshot-tab"}]}]}]}]}}"#
    }

    private static func withID(_ id: String, body: String) -> Data {
        Data(("{\"id\":\"\(id)\"," + String(body.dropFirst()) + "\n").utf8)
    }
}

#if os(iOS)  // LiveCoordinator and MacSession are iOS only: the kit's macOS swift test builds this file too.

// MARK: What the store shows

extension WorkspaceSyncReplayTests {
    /// These read what the person sees: the store the Workspaces rows and the agent card read,
    /// written by the coordinator's own `onTree` and `onRows` consumers, after each publication. A
    /// tree that reached `onTree` but never the store fails them too.
    @MainActor
    @Suite(.serialized, .timeLimit(.minutes(1))) struct Store {
        /// 64 coarse invalidations with an agent's change among them, then 64 more once the first
        /// recovery's list is on its way. The agent's change, applied once that list lands, waits
        /// for its frame. The test holds that frame until the second recovery has asked for its
        /// list, then runs it: one order a real link can take, and the adversarial one (over a
        /// real link the frame usually fires first, while the recovery still reads the Mac's
        /// order and layout). Even then the store shows the agent while that list is in flight: a
        /// starting recovery never holds the frame's agent change for its own tree, behind a
        /// network trip (the change waits at most a display frame, `WorkspaceSync.publish`). It
        /// reaches the Feed in the same publication: the ask Codex showed on that terminal reads
        /// "Answered in the terminal" once the Workspaces row shows it working again. Each burst
        /// costs one recovery list, and the last recovery's whole tree keeps the agent.
        @Test func coarseEventBurstsCoalesceWithoutStarvingAgentUpdates() async throws {
            let team = Self.team()
            defer { UserDefaults.standard.removeObject(forKey: "cmuxMobile.live.mac.\(team)") }
            let (held, heldContinuation) = AsyncStream<Void>.makeStream()
            let channel = ReplayDaemonChannel(holdSnapshotRequests: [3, 4], onSnapshotHeld: { heldContinuation.yield(()) },
                                              notifications: [ReplayDaemonChannel.ask(surface: 1)])
            let store = AppStore(teams: [], activeTeamID: "", workspaces: [], feed: [], tabMemory: .inMemory())
            let feed = FeedStore(items: [])
            let live = Self.coordinator(store: store, channel: channel, team: team, feed: feed)
            defer { live.stop() }
            let (ready, readyContinuation) = AsyncStream<Void>.makeStream()
            let (settled, settledContinuation) = AsyncStream<Void>.makeStream()
            defer {
                for continuation in [heldContinuation, readyContinuation, settledContinuation] { continuation.finish() }
                channel.finish()
            }
            var fullPublications = 0
            var agentInStoreAtPublication: Int?
            var agentInStoreVia = ""
            var askWhenTheAgentShowed: String??
            var afterLastRecovery: WorkspaceTab.AgentStatus??
            let session = try Self.observe(live) { whole, agentChanged in
                if whole { fullPublications += 1 }
                let tab = Self.storeTab(store)
                if tab?.agentStatus == .working, agentInStoreAtPublication == nil {
                    agentInStoreAtPublication = fullPublications
                    agentInStoreVia = "\(whole ? "a whole tree" : "rows (agent changed: \(agentChanged))") with \(channel.listWorkspaceRequests) lists asked"
                    // The Feed as the same publication left it, beside the Workspaces row.
                    askWhenTheAgentShowed = .some(feed.item(id: Self.askID)?.resolution)
                }
                if tab?.title == "bursts-settled" { settledContinuation.yield(()) }
                guard whole else { return }
                if fullPublications == 2 { readyContinuation.yield(()) }
                if fullPublications == 4 {
                    // The store as the second recovery's whole tree left it, before any later row repaints it.
                    afterLastRecovery = .some(tab?.agentStatus)
                    channel.emit(#"{"event":"title-changed","surface":1,"title":"bursts-settled"}"#)
                }
            }
            _ = try await replayValue(ready) { _ in true }
            #expect(Self.storeTab(store) != nil, "the store never got the Mac's tree")
            try await Self.askShown(feed)
            #expect(feed.item(id: Self.askID)?.waitsInTerminal == true, "the Feed does not show Codex's ask open")
            feed.flushDerived()
            #expect(feed.needsYouIDs.contains(Self.askID), "Codex's open ask is not in Needs you")
            let personalBefore = channel.listPersonalRequests
            let layoutBefore = channel.sidebarLayoutRequests
            let sync = session.workspaces
            var heldFrames: [@MainActor () -> Void] = []
            var holdingFrames = false
            sync.nextFrame = { work in
                if holdingFrames { heldFrames.append(work) } else { Task { @MainActor in work() } }
            }
            let coarse = #"{"event":"tab-changed","workspace":1,"screen":1,"pane":1,"surface":1}"#
            let agent = #"{"event":"agent-changed","surface":1,"state":"working","agent":"codex"}"#
            channel.emitBatch(Array(repeating: coarse, count: 64) + [agent])
            // The first recovery's list (the third) is on its way.
            _ = try await replayValue(held) { _ in true }
            // A second burst lands after the first recovery request has begun;
            // its changes legitimately require one further recovery snapshot.
            channel.emitBatch(Array(repeating: coarse, count: 64))
            // From here the frames wait until the second recovery has asked for its list.
            holdingFrames = true
            channel.releaseHeldSnapshot()
            _ = try await replayValue(held) { _ in true }
            holdingFrames = false
            let framesHeld = heldFrames.count
            for frame in heldFrames { frame() }
            #expect(agentInStoreAtPublication != nil,
                    "the store did not show the agent while the second recovery's list was in flight (\(framesHeld) frames held): the recovery held the frame's agent change for its own tree")
            channel.releaseHeldSnapshot()
            _ = try await replayValue(settled) { _ in true }
            print("COARSEBURST agent in the store after publication \(agentInStoreAtPublication.map(String.init) ?? "never"), from \(agentInStoreVia), \(framesHeld) frames held; its ask then: \(String(describing: askWhenTheAgentShowed))")
            #expect(askWhenTheAgentShowed == .some("Answered in the terminal"),
                    "the Workspaces row showed Codex working while the Feed still showed its ask open: \(String(describing: askWhenTheAgentShowed))")
            #expect(feed.item(id: Self.askID)?.resolution == "Answered in the terminal")
            feed.flushDerived()
            #expect(!feed.needsYouIDs.contains(Self.askID), "the answered ask is still in Needs you")
            // The second recovery's whole tree replaced the store's rows: it still shows the agent.
            #expect(afterLastRecovery == .some(.working), "the last recovery's tree lost the agent's state: \(String(describing: afterLastRecovery))")
            #expect(Self.storeTab(store)?.agentStatus == .working)
            #expect(fullPublications == 4)
            #expect(channel.listWorkspaceRequests == 4)
            #expect(channel.listPersonalRequests - personalBefore <= 2)
            #expect(channel.sidebarLayoutRequests - layoutBefore <= 2)
        }

        /// One frame's rows carry an agent's change to the Feed, alone or with a title that came after
        /// it in the same frame (a spinner title, from any terminal): Codex works again, so the ask it
        /// showed is "Answered in the terminal", in the Feed and out of Needs you. Rows published as
        /// a title-only change repaint the Workspaces row and leave the ask open (`onRows`' flag,
        /// `LiveCoordinator`: only an agent change runs `TerminalFeed.treeChanged`).
        @Test(arguments: ["alone", "with a title after it"])
        func aFramesAgentChangeAnswersTheAskInTheFeed(_ frame: String) async throws {
            let team = Self.team()
            defer { UserDefaults.standard.removeObject(forKey: "cmuxMobile.live.mac.\(team)") }
            let channel = ReplayDaemonChannel(notifications: [ReplayDaemonChannel.ask(surface: 1)])
            let store = AppStore(teams: [], activeTeamID: "", workspaces: [], feed: [], tabMemory: .inMemory())
            let feed = FeedStore(items: [])
            let live = Self.coordinator(store: store, channel: channel, team: team, feed: feed)
            defer { live.stop() }
            let (ready, readyContinuation) = AsyncStream<Void>.makeStream()
            defer {
                readyContinuation.finish()
                channel.finish()
            }
            var fullPublications = 0
            var rows: [Bool] = []
            let session = try Self.observe(live) { whole, agentChanged in
                guard whole else { return rows.append(agentChanged) }
                fullPublications += 1
                if fullPublications == 2 { readyContinuation.yield(()) }
            }
            let sync = session.workspaces
            _ = try await replayValue(ready) { _ in true }
            try await Self.askShown(feed)
            await sync.waitForUpdates()
            #expect(feed.item(id: Self.askID)?.waitsInTerminal == true, "the Feed does not show Codex's ask open")
            feed.flushDerived()
            #expect(feed.needsYouIDs.contains(Self.askID), "Codex's open ask is not in Needs you")
            #expect(Self.storeTab(store)?.agentStatus != .working)
            var frames: [@MainActor () -> Void] = []
            sync.nextFrame = { frames.append($0) }
            rows = []
            sync.handle(.agentChanged(surface: 1, state: "working", agent: "codex"))
            if frame != "alone" { sync.handle(.titleChanged(surface: 2, title: "after the agent")) }
            await sync.waitForUpdates()
            #expect(frames.count == 1, "one frame for the frame's changes")
            #expect(rows.isEmpty)
            #expect(feed.item(id: Self.askID)?.resolution == nil, "the ask resolved before the frame")
            for frame in frames { frame() }
            #expect(rows == [true], "the frame's rows lost the agent's change: \(rows)")
            #expect(Self.storeTab(store)?.agentStatus == .working)
            #expect(feed.item(id: Self.askID)?.resolution == "Answered in the terminal",
                    "Codex works again and its ask is still open in the Feed")
            feed.flushDerived()
            #expect(!feed.needsYouIDs.contains(Self.askID), "the answered ask is still in Needs you")
        }

        /// The line goes (a redial, or a link that closes) while a frame still holds Codex's
        /// `working`, alone or with a workspace added in the same frame (a change of which rows
        /// exist). The frame's rows go out as the line goes, with their agent flag, on the
        /// connection that saw Codex wait: the ask reads "Answered in the terminal" and leaves
        /// Needs you. The next connection's first sight of Codex working is no change
        /// (`TerminalFeed.treeChanged` starts its statuses again), so a frame held for the next
        /// list left the ask open until Codex posted again.
        @Test(arguments: ["alone", "with a workspace added"])
        func aFramesAgentChangeAnswersTheAskWhenTheLineGoes(_ frame: String) async throws {
            let team = Self.team()
            defer { UserDefaults.standard.removeObject(forKey: "cmuxMobile.live.mac.\(team)") }
            let channel = ReplayDaemonChannel(notifications: [ReplayDaemonChannel.ask(surface: 1)])
            let store = AppStore(teams: [], activeTeamID: "", workspaces: [], feed: [], tabMemory: .inMemory())
            let feed = FeedStore(items: [])
            let live = Self.coordinator(store: store, channel: channel, team: team, feed: feed)
            defer { live.stop() }
            let (ready, readyContinuation) = AsyncStream<Void>.makeStream()
            defer {
                readyContinuation.finish()
                channel.finish()
            }
            var fullPublications = 0
            var rows: [Bool] = []
            let session = try Self.observe(live) { whole, agentChanged in
                guard whole else { return rows.append(agentChanged) }
                fullPublications += 1
                if fullPublications == 2 { readyContinuation.yield(()) }
            }
            let sync = session.workspaces
            _ = try await replayValue(ready) { _ in true }
            try await Self.askShown(feed)
            await sync.waitForUpdates()
            feed.flushDerived()
            #expect(feed.needsYouIDs.contains(Self.askID), "Codex's open ask is not in Needs you")
            var frames: [@MainActor () -> Void] = []
            sync.nextFrame = { frames.append($0) }
            rows = []
            sync.handle(.agentChanged(surface: 1, state: "working", agent: "codex"))
            if frame != "alone" {
                sync.handle(DaemonEvent.parse(Data(#"{"event":"workspace-added","workspace":9,"workspace_revision":2,"registry_id":"r","entity":{"id":9,"key":"new","name":"New","screens":[]}}"#.utf8)))
            }
            await sync.waitForUpdates()
            #expect(frames.count == 1, "one frame for the frame's changes")
            #expect(rows.isEmpty)
            #expect(feed.item(id: Self.askID)?.resolution == nil, "the ask resolved before the frame")
            await sync.unbind()
            #expect(sync.tree?.workspaces.contains { $0.id == "new" } == (frame != "alone"), "the frame's tree does not hold the workspace added")
            #expect(fullPublications == 2, "a whole tree went out as the line went")
            #expect(rows == [true], "the frame's rows did not go out with their agent flag as the line went: \(rows)")
            #expect(Self.storeTab(store)?.agentStatus == .working)
            #expect(feed.item(id: Self.askID)?.resolution == "Answered in the terminal",
                    "Codex works again and its ask is still open in the Feed after the line went")
            feed.flushDerived()
            #expect(!feed.needsYouIDs.contains(Self.askID), "the answered ask is still in Needs you")
        }

        /// A chat's watch event in the last frame before the line goes (here a link that closes): its
        /// new ask was gathered for the session's next frame (`MacSession`), and the line goes
        /// first. The line hands the ask on: no other line holds the Mac's rows, so it is mapped on
        /// the projection the line left and the chat's row shows it waiting; nothing waits for the
        /// next bind's list.
        @Test func aChatsAskInTheLastFrameReachesItsRowWhenTheLineGoes() async throws {
            let team = Self.team()
            defer { UserDefaults.standard.removeObject(forKey: "cmuxMobile.live.mac.\(team)") }
            let channel = ReplayDaemonChannel(snapshotBody: Self.chatSnapshot)
            let store = AppStore(teams: [], activeTeamID: "", workspaces: [], feed: [], tabMemory: .inMemory())
            let live = Self.coordinator(store: store, channel: channel, team: team)
            defer { live.stop() }
            let (ready, readyContinuation) = AsyncStream<Void>.makeStream()
            defer {
                readyContinuation.finish()
                channel.finish()
            }
            var fullPublications = 0
            var rows: [Bool] = []
            let session = try Self.observe(live) { whole, agentChanged in
                guard whole else { return rows.append(agentChanged) }
                fullPublications += 1
                if fullPublications == 2 { readyContinuation.yield(()) }
            }
            let sync = session.workspaces
            _ = try await replayValue(ready) { _ in true }
            await sync.waitForUpdates()
            let chatTab = { store.workspaces.first { $0.macID == "m1" }?.tabs.first { $0.id == "s3" } }
            #expect(chatTab()?.kind == .agent, "the store has no chat tab")
            #expect(chatTab()?.agentStatus != .waiting)
            var frames: [@MainActor () -> Void] = []
            session.nextFrame = { frames.append($0) }
            rows = []
            session.acpmux.sessions["sess-1"] = try #require(AcpmuxSession(.object(
                ["sessionId": .string("sess-1"), "harness": .string("claude"), "pendingPermissions": .number(1)])))
            session.schedulePendingSync(chats: ["sess-1"])
            #expect(frames.count == 1, "the chat's ask waits for the session's frame")
            await sync.unbind()
            await sync.waitForUpdates()
            #expect(chatTab()?.agentStatus == .waiting, "the chat's ask never reached its row before the next list")
            #expect(rows == [false], "the chat's rows: \(rows) (never with the agent flag, after the line went)")
            #expect(fullPublications == 2, "a whole tree went out as the line went")
        }

        /// The same ask, waiting in the session's frame when the Mac closes the bound channel (its
        /// daemon dropped the phone's connection; the link stays up). The loss goes through the same
        /// path as the line's own unbind (`channelClosed` → `stopUpdates`): the ask is handed on once,
        /// as rows without the agent flag, and no whole tree goes out for the line that went
        /// (review M2 of #66704: the Mac-side close is a new way into the hand-on).
        @Test func aChatsAskInTheLastFrameReachesItsRowWhenTheMacClosesTheChannel() async throws {
            let team = Self.team()
            defer { UserDefaults.standard.removeObject(forKey: "cmuxMobile.live.mac.\(team)") }
            let channel = ReplayDaemonChannel(snapshotBody: Self.chatSnapshot)
            let store = AppStore(teams: [], activeTeamID: "", workspaces: [], feed: [], tabMemory: .inMemory())
            let live = Self.coordinator(store: store, channel: channel, team: team)
            defer { live.stop() }
            let (ready, readyContinuation) = AsyncStream<Void>.makeStream()
            let (lost, lostContinuation) = AsyncStream<Void>.makeStream()
            defer {
                readyContinuation.finish()
                lostContinuation.finish()
                channel.finish()
            }
            var fullPublications = 0
            var rows: [Bool] = []
            let session = try Self.observe(live) { whole, agentChanged in
                guard whole else { return rows.append(agentChanged) }
                fullPublications += 1
                if fullPublications == 2 { readyContinuation.yield(()) }
            }
            let sync = session.workspaces
            let consumeLoss = sync.onChannelLost
            sync.onChannelLost = { owner in
                consumeLoss?(owner)
                lostContinuation.yield(())
            }
            _ = try await replayValue(ready) { _ in true }
            await sync.waitForUpdates()
            let chatTab = { store.workspaces.first { $0.macID == "m1" }?.tabs.first { $0.id == "s3" } }
            #expect(chatTab()?.kind == .agent, "the store has no chat tab")
            #expect(chatTab()?.agentStatus != .waiting)
            var frames: [@MainActor () -> Void] = []
            session.nextFrame = { frames.append($0) }
            rows = []
            session.acpmux.sessions["sess-1"] = try #require(AcpmuxSession(.object(
                ["sessionId": .string("sess-1"), "harness": .string("claude"), "pendingPermissions": .number(1)])))
            session.schedulePendingSync(chats: ["sess-1"])
            #expect(frames.count == 1, "the chat's ask waits for the session's frame")
            channel.finish()
            _ = try await replayValue(lost) { _ in true }
            #expect(sync.daemon == nil, "the closed channel stayed bound")
            await sync.waitForUpdates()
            #expect(chatTab()?.agentStatus == .waiting, "the chat's ask never reached its row after the Mac closed the channel")
            #expect(rows == [false], "the chat's rows: \(rows) (once, never with the agent flag, after the line went)")
            #expect(fullPublications == 2, "a whole tree went out for the line the Mac closed")
        }

        /// The same chat ask, waiting in the session's frame as a redial replaces the line (a
        /// probe that failed, a long background: make before break, `bind(prepared)` to the same Mac
        /// while bound). The new line holds the Mac's rows from its first step, so the line that
        /// went hands it nothing: its rows never reach the consumers, and it writes nothing to the
        /// projection the new line may take back. The new line shows the ask from its own list,
        /// whether the Mac answers that list `unchanged` (the projection is taken back, and read as
        /// it holds the rows) or whole (the tree moved: a fresh projection). The list after it is
        /// answered `unchanged`, so nothing writes the row again: what the bind shows is what stays.
        @Test(arguments: ["unchanged", "whole"])
        func aChatsAskWaitingAsARedialReplacesTheLineReachesItsRow(_ list: String) async throws {
            let team = Self.team()
            let mac = Self.ownMac()
            defer {
                UserDefaults.standard.removeObject(forKey: "cmuxMobile.live.mac.\(team)")
                WorkspaceSync.noteHeld(nil, macID: mac)
            }
            // The Mac's tree at revision `t1`, and on the redial still `t1` (answered `unchanged`)
            // or moved to `t2` (sent whole); each line's later lists are answered `unchanged`.
            let first = Self.chatSnapshot(revision: "t1")
            let channel = ReplayDaemonChannel(snapshotBody: first, capabilities: [WorkspaceSync.knownCapability],
                                              unchangedRevision: "t1")
            let store = AppStore(teams: [], activeTeamID: "", workspaces: [], feed: [], tabMemory: .inMemory())
            let live = Self.coordinator(store: store, channel: channel, team: team, mac: mac)
            defer { live.stop() }
            let (ready, readyContinuation) = AsyncStream<Void>.makeStream()
            let revision = list == "unchanged" ? "t1" : "t2"
            let redial = ReplayDaemonChannel(snapshotBody: Self.chatSnapshot(revision: revision),
                                             capabilities: [WorkspaceSync.knownCapability], unchangedRevision: revision)
            defer {
                readyContinuation.finish()
                channel.finish()
                redial.finish()
            }
            var fullPublications = 0
            var rows: [Bool] = []
            let session = try Self.observe(live, mac: mac) { whole, agentChanged in
                guard whole else { return rows.append(agentChanged) }
                fullPublications += 1
                readyContinuation.yield(())
            }
            let sync = session.workspaces
            _ = try await replayValue(ready) { _ in true }
            // The list after the bind is answered `unchanged`: the line is quiet.
            _ = try await sync.listNow()
            let chatTab = { store.workspaces.first { $0.macID == mac }?.tabs.first { $0.id == "s3" } }
            #expect(chatTab()?.kind == .agent, "the store has no chat tab")
            #expect(chatTab()?.agentStatus != .waiting)
            var frames: [@MainActor () -> Void] = []
            session.nextFrame = { frames.append($0) }
            rows = []
            let wholeBefore = fullPublications
            session.acpmux.sessions["sess-1"] = try #require(AcpmuxSession(.object(
                ["sessionId": .string("sess-1"), "harness": .string("claude"), "pendingPermissions": .number(1)])))
            session.schedulePendingSync(chats: ["sess-1"])
            #expect(frames.count == 1, "the chat's ask waits for the session's frame")
            let left = sync.projection
            let writes = await left.rosterWrites
            let prepared = await WorkspaceSync.prepare(redial, deviceID: "test", deviceName: "iPhone", macID: mac, sendsKnown: true)
            await sync.bind(prepared, macID: mac, owner: MockMacLink())
            await sync.waitForUpdates()
            #expect(redial.listWorkspaceRequests == (list == "unchanged" ? 0 : 1),
                    "the redial's list was not answered \(list): \(redial.listWorkspaceRequests) whole")
            #expect(rows.isEmpty, "the line that went published its rows after the redial bound: \(rows)")
            // Taken back (`unchanged`), the projection gets one roster: the redial's own.
            #expect(await left.rosterWrites == writes + (list == "unchanged" ? 1 : 0),
                    "the line that went wrote its roster to the projection after the redial bound")
            #expect((sync.projection === left) == (list == "unchanged"))
            #expect(fullPublications == wholeBefore + 1, "the redial's list did not go out whole")
            #expect(chatTab()?.agentStatus == .waiting, "the redial's list (\(list)) left the chat's ask off its row")
            _ = try await sync.listNow()
            #expect(redial.unchangedLists >= 1, "the list after the redial was read whole")
            #expect(rows.isEmpty)
            #expect(chatTab()?.agentStatus == .waiting, "the chat's ask left its row after the redial")
        }

        /// The line goes (a link that closes) with a chat's ask waiting and hands the ask on, and a
        /// redial to the same Mac binds while that write is on its way: still going to the
        /// projection actor (`checked`), or landed with its rows not yet out (`written`). The test
        /// holds the line that went there, as the actor hop or a main actor busy with the queued
        /// bind would. The Mac answers the redial's list `unchanged`, so the redial takes the
        /// projection back: only once the write has landed (`lineWork`), and it shows the rows as
        /// the projection holds them, the ask included, not the tree last published from it. The
        /// line that went publishes nothing once the redial holds the rows. In `checked`, the
        /// redial's own roster has Codex working: a write landing after the redial took the
        /// projection back would put the going line's roster back under the redial's rows, and the
        /// next whole tree (a workspace added) would show Codex idle on its row.
        @Test(arguments: [WorkspaceSync.HandOnStep.checked, .written])
        func aRedialWhileTheLineThatWentWritesItsAskShowsTheAsk(_ step: WorkspaceSync.HandOnStep) async throws {
            let team = Self.team()
            let mac = Self.ownMac()
            defer {
                UserDefaults.standard.removeObject(forKey: "cmuxMobile.live.mac.\(team)")
                WorkspaceSync.noteHeld(nil, macID: mac)
            }
            let snapshot = Self.chatSnapshot(revision: "t1")
            let channel = ReplayDaemonChannel(snapshotBody: snapshot, capabilities: [WorkspaceSync.knownCapability],
                                              unchangedRevision: "t1")
            let codexWorking = #"{"ok":true,"data":{"agents":[{"surface":1,"state":"working","agent":"codex"}]}}"#
            let redial = ReplayDaemonChannel(snapshotBody: snapshot, capabilities: [WorkspaceSync.knownCapability],
                                             unchangedRevision: "t1", agentsBody: step == .checked ? codexWorking : nil)
            let store = AppStore(teams: [], activeTeamID: "", workspaces: [], feed: [], tabMemory: .inMemory())
            let live = Self.coordinator(store: store, channel: channel, team: team, mac: mac)
            defer { live.stop() }
            let (ready, readyContinuation) = AsyncStream<Void>.makeStream()
            let (held, heldContinuation) = AsyncStream<Void>.makeStream()
            let (gate, gateContinuation) = AsyncStream<Void>.makeStream()
            let (wholeAgain, wholeAgainContinuation) = AsyncStream<Void>.makeStream()
            var watchingWhole = false
            defer {
                readyContinuation.finish()
                heldContinuation.finish()
                gateContinuation.finish()
                wholeAgainContinuation.finish()
                channel.finish()
                redial.finish()
            }
            var fullPublications = 0
            var rows: [Bool] = []
            let session = try Self.observe(live, mac: mac) { whole, agentChanged in
                guard whole else { return rows.append(agentChanged) }
                fullPublications += 1
                readyContinuation.yield(())
                if watchingWhole { wholeAgainContinuation.yield(()) }
            }
            let sync = session.workspaces
            _ = try await replayValue(ready) { _ in true }
            _ = try await sync.listNow()
            let chatTab = { store.workspaces.first { $0.macID == mac }?.tabs.first { $0.id == "s3" } }
            #expect(chatTab()?.kind == .agent, "the store has no chat tab")
            #expect(chatTab()?.agentStatus != .waiting)
            var frames: [@MainActor () -> Void] = []
            session.nextFrame = { frames.append($0) }
            session.acpmux.sessions["sess-1"] = try #require(AcpmuxSession(.object(
                ["sessionId": .string("sess-1"), "harness": .string("claude"), "pendingPermissions": .number(1)])))
            session.schedulePendingSync(chats: ["sess-1"])
            sync.onHandOn = { at in
                guard at == step else { return }
                heldContinuation.yield(())
                for await _ in gate { break }
            }
            let left = sync.projection
            rows = []
            let wholeBefore = fullPublications
            await sync.unbind()
            _ = try await replayValue(held) { _ in true }
            #expect(rows.isEmpty)
            #expect(chatTab()?.agentStatus != .waiting, "the line that went published before the test let it")
            // The write goes on as the redial is about to take the projection back: the redial waits for it.
            sync.onTakingBack = { gateContinuation.yield(()) }
            let prepared = await WorkspaceSync.prepare(redial, deviceID: "test", deviceName: "iPhone", macID: mac, sendsKnown: true)
            await sync.bind(prepared, macID: mac, owner: MockMacLink())
            // A redial that missed the held path never opened the gate: open it, so the test fails below, not hangs.
            gateContinuation.finish()
            await sync.waitForUpdates()
            #expect(redial.listWorkspaceRequests == 0, "the redial's list was read whole")
            #expect(sync.projection === left, "the redial did not take the projection back")
            #expect(rows.isEmpty, "the line that went published its rows after the redial bound: \(rows)")
            #expect(fullPublications == wholeBefore + 1)
            #expect(chatTab()?.agentStatus == .waiting, "the redial showed the tree last published, without the ask the projection holds")
            guard step == .checked else { return }
            #expect(Self.storeTab(store, mac: mac)?.agentStatus == .working, "the redial's list did not show its own roster")
            // A workspace added: the whole tree goes out, as the projection holds it.
            watchingWhole = true
            redial.emit(#"{"event":"workspace-added","workspace":9,"workspace_revision":2,"registry_id":"r","entity":{"id":9,"key":"new","name":"New","screens":[]}}"#)
            _ = try await replayValue(wholeAgain) { _ in true }
            #expect(store.workspaces.contains { $0.macID == mac && $0.id == "new" }, "the workspace added is not in the store")
            #expect(Self.storeTab(store, mac: mac)?.agentStatus == .working,
                    "the going line's write landed after the redial took the projection back: its roster is under the redial's rows")
        }

        /// `chatSnapshot` as a whole list of `known` (`list-workspaces-known-v1`): with its tree revision.
        static func chatSnapshot(revision: String) -> String {
            chatSnapshot.replacingOccurrences(of: #""registry_id":"r","#, with: #""registry_id":"r","tree_revision":"\#(revision)","#)
        }

        /// A workspace with a terminal (surface 1) and a chat (surface 3, acpmux session `sess-1`).
        static let chatSnapshot = #"{"ok":true,"data":{"workspace_revision":1,"registry_id":"r","workspaces":[{"id":1,"key":"one","name":"One","screens":[{"id":1,"panes":[{"id":1,"tabs":[{"surface":1,"kind":"pty","title":"snapshot-title"},{"surface":3,"kind":"conversation","title":"","conversation":{"agent_session":{"host":"install:x","session":"sess-1","harness":"claude"}}}]}]}]}]}}"#

        /// Finding 3's guard (#47342 review), in the store: an agent's change waits for its frame, and
        /// a tree lands before that frame fires: a foreground catch-up's whole tree, its `unchanged`
        /// answer, or a recovery list. A whole tree replaces the frame (which never publishes its
        /// older tree over it), so it must be built from the roster that already holds the change:
        /// the store shows the agent working at once and keeps it. A tree built from an older roster
        /// leaves the agent idle for good, as nothing publishes the dropped frame's change again.
        /// The tree carries the change to the Feed too: Codex's ask reads "Answered in the terminal".
        @Test(arguments: ["catch-up", "catch-up unchanged", "list"])
        func aTreeBeforeTheFrameKeepsTheFramesAgentChange(_ replacement: String) async throws {
            let team = Self.team()
            defer { UserDefaults.standard.removeObject(forKey: "cmuxMobile.live.mac.\(team)") }
            let channel = ReplayDaemonChannel(capabilities: [WorkspaceSync.knownCapability],
                                              notifications: [ReplayDaemonChannel.ask(surface: 1)])
            let store = AppStore(teams: [], activeTeamID: "", workspaces: [], feed: [], tabMemory: .inMemory())
            let feed = FeedStore(items: [])
            let live = Self.coordinator(store: store, channel: channel, team: team, feed: feed)
            defer { live.stop() }
            let (ready, readyContinuation) = AsyncStream<Void>.makeStream()
            let (scheduled, scheduledContinuation) = AsyncStream<Void>.makeStream()
            defer {
                readyContinuation.finish()
                scheduledContinuation.finish()
                channel.finish()
            }
            var fullPublications = 0
            let session = try Self.observe(live) { whole, _ in
                if whole { fullPublications += 1 }
                if whole, fullPublications == 2 { readyContinuation.yield(()) }
            }
            let sync = session.workspaces
            _ = try await replayValue(ready) { _ in true }
            try await Self.askShown(feed)
            await sync.waitForUpdates()
            #expect(Self.storeTab(store)?.agentStatus != .working)
            #expect(feed.item(id: Self.askID)?.waitsInTerminal == true, "the Feed does not show Codex's ask open")
            var frames: [@MainActor () -> Void] = []
            sync.nextFrame = { frame in
                frames.append(frame)
                scheduledContinuation.yield(())
            }
            channel.emit(#"{"event":"agent-changed","surface":1,"state":"working","agent":"codex"}"#)
            _ = try await replayValue(scheduled) { _ in true }
            #expect(Self.storeTab(store)?.agentStatus != .working, "the change waits for its frame")
            switch replacement {
            case "list":
                await sync.refresh()
            default:
                let start = try #require(await sync.catchUpStart())
                let applied = await sync.applyCatchUp(Data(ReplayDaemonChannel.snapshot(title: "caught-up").utf8),
                                                      unchanged: replacement == "catch-up unchanged",
                                                      coveredThrough: start.coveredThrough, line: start.line)
                #expect(applied)
            }
            #expect(Self.storeTab(store)?.agentStatus == .working, "the \(replacement) left the store without the frame's agent change")
            #expect(feed.item(id: Self.askID)?.resolution == "Answered in the terminal",
                    "the \(replacement) showed Codex working and left its ask open in the Feed")
            let published = sync.publications
            for frame in frames { frame() }
            #expect(sync.publications == published, "the frame published after the \(replacement)")
            #expect(Self.storeTab(store)?.agentStatus == .working)
            #expect(session.tree?.workspaces.first?.tabs.first?.agentStatus == .working, "the coordinator's applied tree")
        }

        // MARK: Harness

        static func team() -> String { "t-replay-\(UUID().uuidString.prefix(8).lowercased())" }

        /// The Feed item of `ReplayDaemonChannel.ask` on the Mac `m1`.
        static let askID = "term-m1-ntf_1"

        /// The tab of surface 1 as the store holds it (`s1` on the Mac `mac`, `m1`).
        static func storeTab(_ store: AppStore, mac: String = "m1") -> WorkspaceTab? {
            store.workspaces.first { $0.macID == mac }?.tabs.first { $0.id == "s1" }
        }

        /// A Mac id no other test uses. The held tree's revision is kept per Mac id for the whole
        /// process (`WorkspaceSync.heldKnown`), and suites run in parallel: a redial test whose Mac
        /// another test also binds could find that Mac's revision gone and list whole.
        static func ownMac() -> String { "m-\(UUID().uuidString.prefix(8).lowercased())" }

        /// Returns once the Feed holds the ask (the coordinator's first ledger read).
        static func askShown(_ feed: FeedStore) async throws {
            guard feed.item(id: askID) == nil else { return }
            let (shown, continuation) = AsyncStream<Void>.makeStream()
            let itemsChange = feed.onItemsChange
            feed.onItemsChange = { items in
                itemsChange?(items)
                if items.contains(where: { $0.id == askID }) { continuation.yield(()) }
            }
            defer {
                feed.onItemsChange = itemsChange
                continuation.finish()
            }
            _ = try await replayValue(shown) { _ in true }
        }

        /// A coordinator signed in to `team`, whose one Mac, `mac` (`m1`), answers on `channel`. The
        /// Feed's derived pass runs at the next main-actor turn, as on a host without a display.
        fileprivate static func coordinator(store: AppStore, channel: ReplayDaemonChannel, team: String,
                                            feed: FeedStore = FeedStore(items: []), mac: String = "m1") -> LiveCoordinator {
            let host = "svc-\(UUID().uuidString.prefix(8).lowercased()).cmuxMobile.test"
            let userID = "user-\(UUID().uuidString)"
            let snapshots = LiveSnapshotStore(directory: FileManager.default.temporaryDirectory
                .appending(path: "cmux-mobile-replay-\(UUID().uuidString)"))
            snapshots.save(LiveSnapshot(
                teamID: team, teamName: "One",
                macs: [MacDevice(id: mac, name: "Studio", isOnline: true)],
                linkedMacID: mac,
                workspaces: [mac: .init(workspaces: [], savedAt: Date(timeIntervalSince1970: 1_000))]
            ), accountID: userID)
            snapshots.flush()
            let live = LiveCoordinator(
                store: store,
                api: LiveAPI(baseURL: URL(string: "https://\(host)")!, session: ServiceStub.session()) { _ in "token" },
                identity: DeviceIdentity(link: UUID().uuidString, presence: UUID().uuidString),
                userID: userID, deviceName: "iPhone", transport: .wireGuard, dialer: ReplayLinkDialer(channel: channel),
                feedStore: feed, snapshots: snapshots
            )
            feed.derivedScheduler = { work in Task { @MainActor in work() } }
            return live
        }

        /// The coordinator's session for `mac` (`m1`), its `WorkspaceSync` consumers wrapped so `after` runs
        /// once each publication went through them (`whole`: an `onTree`, which hands the Feed every
        /// agent; else `onRows`, with its `agentChanged` flag). Its frames run at the next main-actor
        /// turn, as on a host without a display: no display link, whose ticks a test cannot order. The
        /// coordinator makes the session as it starts, before its link dials, so no publication goes
        /// by unseen.
        static func observe(_ live: LiveCoordinator, mac: String = "m1",
                            after: @escaping @MainActor (_ whole: Bool, _ agentChanged: Bool) -> Void) throws -> MacSession {
            let session = try #require(live.sessions[mac], "the coordinator made no session for its linked Mac")
            let sync = session.workspaces
            sync.nextFrame = { work in Task { @MainActor in work() } }
            let consumeTree = sync.onTree
            let consumeRows = sync.onRows
            sync.onTree = { tree in
                consumeTree?(tree)
                after(true, true)
            }
            sync.onRows = { tree, ids, agentChanged in
                consumeRows?(tree, ids, agentChanged)
                after(false, agentChanged)
            }
            return session
        }
    }
}

/// Dials one Mac whose `daemon` channel is `channel`; its other channels never answer.
private struct ReplayLinkDialer: MacLinkDialer {
    let channel: ReplayDaemonChannel

    func dial(_ endpoint: LinkEndpoint, transport: CmuxMobileTransport.TransportKind, accessToken: String) async throws -> any MacLink {
        ReplayLink(channel: channel, transport: transport)
    }
}

private final class ReplayLink: MacLink, @unchecked Sendable {
    let transport: CmuxMobileTransport.TransportKind
    let states: AsyncStream<LinkState>
    private let continuation: AsyncStream<LinkState>.Continuation
    private let channel: ReplayDaemonChannel
    private let silent: MockMacLink

    init(channel: ReplayDaemonChannel, transport: CmuxMobileTransport.TransportKind) {
        self.channel = channel
        self.transport = transport
        silent = MockMacLink(transport: transport) { _, _ in [] }
        (states, continuation) = AsyncStream.makeStream()
        continuation.yield(.connected(transport, .direct, rttMillis: 5))
    }

    var connectedPath: LinkPathKind? { .direct }

    func openChannel(service: String, args: [String: String]) async throws -> any LinkChannel {
        service == "daemon" ? channel : try await silent.openChannel(service: service, args: args)
    }

    func ping() async throws -> UInt32 { 5 }

    func close() async {
        continuation.yield(.disconnected(reason: "closed"))
        continuation.finish()
    }
}
#endif
