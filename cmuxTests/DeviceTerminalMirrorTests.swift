import CmuxMobileRPC
import CmuxMobileHost
import CmuxTerminal
import CmuxTerminalSharing
import CmuxTerminalSizing
import Foundation
import GhosttyKit
import Testing

#if canImport(cmux_DEV)
@testable import cmux_DEV
#elseif canImport(cmux)
@testable import cmux
#endif

/// A projected device terminal is a manual-mirror Ghostty pane fed raw PTY
/// bytes; these pin the two pure edges of that path: how host events decode
/// per surface, and that opening a pane cannot resize the host terminal.
@MainActor
@Suite("Devices: terminal mirror events and grid")
struct DeviceTerminalMirrorTests {
    private let surfaceID = UUID()

    @Test("A slow Mac keeps the latest grid for each surface without changing phone event admission")
    func pendingGridUpdatesAreBoundedAndSurfaceScoped() {
        let topic = DeviceTerminalGridPublisher.eventTopic
        let queue = MobileHostConnectionEventQueue(maximumEventCount: 1, maximumByteCount: 4)
        queue.updateSubscribedTopics([topic, "terminal.bytes"])
        for value in 0..<100 {
            _ = queue.enqueue(topic: topic, coalesceKey: "first", isFullRenderGridFrame: false, frame: Data([UInt8(value)]))
        }
        let second = queue.enqueue(topic: topic, coalesceKey: "second", isFullRenderGridFrame: false, frame: Data([200]))
        #expect(!second.admitted, "A distinct Mac grid must close the connection instead of growing the queue")
        let bytes = queue.enqueue(topic: "terminal.bytes", coalesceKey: "first", isFullRenderGridFrame: false, frame: Data([0]))
        #expect(!bytes.admitted)
        #expect(queue.count == 1, "Overflow must retain the first grid and reject later events")
        #expect(queue.byteCount == 1)
        #expect(queue.dequeue()?.frame == Data([99]))
        #expect(queue.dequeue() == nil)
        #expect(queue.byteCount == 0)
        let phone = MobileHostConnectionEventQueue()
        phone.updateSubscribedTopics(["terminal.updated", "terminal.render_grid"])
        #expect(!phone.enqueue(topic: topic, coalesceKey: "first", isFullRenderGridFrame: false, frame: Data([1])).admitted)
    }

    @Test("Global render ticks emit only changed Mac dimensions and reuse the live surface index")
    func gridPublishingIsBoundedByGeometryChanges() {
        let other = UUID()
        var publisher = DeviceTerminalGridPublisher()
        var grids = [surfaceID: DeviceTerminalGridPublisher.Grid(columns: 80, rows: 24, generation: 1),
                     other: DeviceTerminalGridPublisher.Grid(columns: 120, rows: 40, generation: 1)]
        var indexReads = 0
        var emitted: [UUID] = []
        func update(topology: UInt64 = 1) {
            publisher.refresh(updatedSurfaceIDs: [surfaceID], global: true, topologyGeneration: topology,
                allSurfaceIDs: { indexReads += 1; return Set(grids.keys) },
                sample: { grids[$0] }, publish: { id, _ in emitted.append(id) })
        }
        update()
        #expect(Set(emitted) == [surfaceID, other])
        emitted.removeAll()
        for _ in 0..<100 { update() }
        #expect(emitted.isEmpty, "Typing and render ticks must not cause replays when dimensions have not changed")
        #expect(indexReads == 1)
        grids[surfaceID] = .init(columns: 60, rows: 24, generation: 1)
        update()
        #expect(emitted == [surfaceID])
        emitted.removeAll()
        grids[other] = nil
        update(topology: 2)
        #expect(emitted.isEmpty)
        #expect(indexReads == 2)
        publisher.reset()
        update(topology: 2)
        #expect(emitted == [surfaceID], "A new subscriber receives the current dimensions")
    }

    @Test func deviceNoticeDismissesWithoutClosingAndResetsAfterRecovery() {
        var retries = 0
        let status = DeviceTerminalAttachmentStatus()
        status.onRetry = { retries += 1 }
        status.update(connected: false, connecting: false)
        #expect(status.presentation?.showsReconnectButton == true)
        status.dismiss()
        #expect(status.presentation == nil)
        status.update(connected: false, connecting: true)
        status.update(connected: false, connecting: false)
        #expect(status.presentation == nil, "Background retries cannot resurrect a dismissed notice")
        status.retry()
        #expect(retries == 1)
        #expect(status.presentation != nil)
        status.update(connected: true, connecting: false)
        #expect(status.presentation == nil)
        status.update(connected: false, connecting: false)
        #expect(status.presentation != nil, "A later disconnection gets its own notice")
    }

    private func envelope(_ topic: String, _ object: [String: Any]) throws -> MobileEventEnvelope {
        MobileEventEnvelope(topic: topic, payloadJSON: try JSONSerialization.data(withJSONObject: object), streamID: nil)
    }

    @Test("Opening a smaller Mac mirror does not resize the host terminal", .timeLimit(.minutes(1)))
    func mirrorAttachPreservesHostGrid() async throws {
        let requests = AsyncStream<String>.makeStream()
        let events = DeviceLinkTerminalEvents()
        let surface = TerminalSurface(
            tabId: UUID(), context: GHOSTTY_SURFACE_CONTEXT_SPLIT,
            configTemplate: nil, ioMode: .manualMirror
        )
        var methods: [String] = []
        let session = DeviceTerminalMirrorSession(
            remoteWorkspaceID: "workspace", remoteSurfaceID: surfaceID,
            events: events, isConnected: { true },
            requestData: { method, params in
                methods.append(method)
                #expect(params["viewport_columns"] == nil)
                #expect(params["viewport_rows"] == nil)
                requests.continuation.yield(method)
                return try JSONSerialization.data(withJSONObject: [
                    "columns": 160, "rows": 48, "seq": 0, "data_b64": ""
                ])
            }
        )
        defer { session.stop(); events.finishAll(); requests.continuation.finish() }
        session.bind(surface: surface)
        // The actual renderer callback runs before attach when the new pane
        // receives its first (smaller) size. It must not negotiate the host down.
        surface.onManualSizeApplied?(TerminalSurfaceRawSizingSample(
            columns: 80, rows: 24, cellWidthPx: 14, cellHeightPx: 30,
            surfaceWidthPx: 1120, surfaceHeightPx: 720,
            viewBoundsPt: CGSize(width: 560, height: 360), backingScale: 2
        ))
        session.start()
        for await method in requests.stream {
            if method == "mobile.terminal.replay" { break }
        }
        #expect(methods == ["mobile.terminal.replay"])
    }

    @Test("A viewing Mac decodes the host's size state and detach pushes for its surface")
    func sizingPushesDecodePerSurface() throws {
        let state = #"{"generation":2,"cols":118,"rows":38,"reason":"latest","owners":["mac:h"],"policy":{"mode":"latest","priority":[],"fixed":null},"participants":[]}"#
        let sizePayload = Data(#"{"surface_id":"\#(surfaceID.uuidString)","state":\#(state),"self_participant_id":"mobile:mac-1"}"#.utf8)
        let sized = try #require(DeviceTerminalEvent.decode(MobileEventEnvelope(topic: DeviceTerminalEvent.sizeStateTopic, payloadJSON: sizePayload, streamID: nil)))
        #expect(sized.surfaceID == surfaceID)
        guard case let .sizeState(decoded, selfID) = sized.event else {
            Issue.record("expected sizeState, got \(sized.event)")
            return
        }
        #expect(decoded.size == TerminalGridSize(cols: 118, rows: 38))
        #expect(selfID == "mobile:mac-1")
        let detachedPayload = Data(#"{"surface_id":"\#(surfaceID.uuidString)","reason":"disconnected-by","by":{"display_name":"Kai"},"at":"2026-09-30T12:00:00Z"}"#.utf8)
        let detached = try #require(DeviceTerminalEvent.decode(MobileEventEnvelope(topic: DeviceTerminalEvent.detachedTopic, payloadJSON: detachedPayload, streamID: nil)))
        guard case let .sharingDetached(reason, _) = detached.event else {
            Issue.record("expected sharingDetached, got \(detached.event)")
            return
        }
        #expect(reason == .disconnectedBy(TerminalDetachActor(displayName: "Kai")))
        #expect(DeviceLink.eventTopics.isSuperset(of: [DeviceTerminalEvent.sizeStateTopic, DeviceTerminalEvent.detachedTopic]))
    }

    @Test("A viewing Mac's input names its client, and a detach reaches its viewer", .timeLimit(.minutes(1)))
    func participantInputCarriesClientID() async throws {
        let events = DeviceLinkTerminalEvents()
        var inputs: [[String: Any]] = []
        let session = DeviceTerminalMirrorSession(
            remoteWorkspaceID: "workspace", remoteSurfaceID: surfaceID,
            events: events, isConnected: { true },
            requestData: { method, params in
                if method == "mobile.terminal.input" { inputs.append(params) }
                return try JSONSerialization.data(withJSONObject: ["columns": 80, "rows": 24, "seq": 0, "data_b64": ""])
            },
            viewer: RemoteMacTerminalViewer(clientID: "mac-1", identity: TerminalSharingIdentity(deviceName: "Studio", deviceID: "d1"))
        )
        defer { session.stop(); events.finishAll() }
        session.start()
        try await Self.waitUntil { session.phase == .attached }
        session.inputRouter.enqueue(.bytes(Data("x".utf8)))
        try await Self.waitUntil { !inputs.isEmpty }
        #expect(inputs.first?["client_id"] as? String == "mac-1")
        events.send(.sharingDetached(.disconnectedBy(nil), at: nil), surfaceID: surfaceID)
        try await Self.waitUntil { session.viewer?.detachment != nil }
    }

    /// The mirror's Ghostty answers the queries in the host's output stream
    /// and reports its own focus, but the host terminal already answered and
    /// owns focus; forwarding those typed stray text into live agents
    /// (https://github.com/manaflow-ai/cmux/issues/21775).
    @Test("A viewing Mac forwards keystrokes but not its mirror's query replies or focus reports", .timeLimit(.minutes(1)))
    func mirrorRepliesNeverReachTheHost() async throws {
        let events = DeviceLinkTerminalEvents()
        var sent: [String] = []
        let session = Self.inputRecordingSession(surfaceID: surfaceID, events: events, isConnected: { true }) {
            sent.append($0)
        }
        defer { session.stop(); events.finishAll() }
        session.start()
        try await Self.waitUntil { session.phase == .attached }
        let writes = [
            "a",
            "\u{1B}[?62;22c",                     // DA1
            "\u{1B}[>1;10;0c",                    // DA2
            "\u{1B}[12;40R",                      // CPR
            "\u{1B}[?12;40;1R",                   // DECXCPR
            "\u{1B}[0n",                          // DSR
            "\u{1B}[?2004;1$y",                   // DECRPM
            "\u{1B}[8;24;80t",                    // window size report
            "\u{1B}[?1u",                         // Kitty keyboard flags
            "\u{1B}]11;rgb:1e1e/1e1e/1e1e\u{1B}\\", // OSC 11 color
            "\u{1B}]10;rgb:ffff/ffff/ffff\u{07}",   // OSC 10 color
            "\u{1B}P>|ghostty 1.3\u{1B}\\",        // XTVERSION
            "\u{1B}_Gi=1;OK\u{1B}\\",                // Kitty graphics
            "\u{1B}[I",                           // focus in
            "\u{1B}[O",                           // focus out
            "\u{1B}[27u",                         // Kitty Escape key
            "\u{1B}[<0;12;5M",                    // SGR mouse press
            "b\r",
        ]
        for write in writes { session.inputRouter.enqueue(.bytes(Data(write.utf8))) }
        try await Self.waitUntil { sent.joined().hasSuffix("b\r") }
        #expect(sent.joined() == "a\u{1B}[27u\u{1B}[<0;12;5Mb\r")
    }

    @Test("A reserved pane delivers what was typed before its Mac attached", .timeLimit(.minutes(1)))
    func adoptedPaneDeliversInputTypedBeforeAttach() async throws {
        let events = DeviceLinkTerminalEvents()
        var sent: [String] = []
        let session = Self.inputRecordingSession(surfaceID: surfaceID, events: events, isConnected: { true }) {
            sent.append($0)
        }
        defer { session.stop(); events.finishAll() }
        let relay = CloudOptimisticInputRelay()
        relay.send(.bytes(Data("ls\r".utf8)))
        session.adopt(relay)
        session.start()
        try await Self.waitUntil { !sent.isEmpty }
        #expect(sent == ["ls\r"])
    }

    @Test("A reserved pane keeps its input until an attach is not immediately replaced", .timeLimit(.minutes(1)))
    func adoptedPaneWaitsForTheAttachThatSticks() async throws {
        let events = DeviceLinkTerminalEvents()
        let gate = AsyncStream<Void>.makeStream()
        var replays = 0
        var sent: [String] = []
        let session = DeviceTerminalMirrorSession(
            remoteWorkspaceID: "workspace", remoteSurfaceID: surfaceID,
            events: events, isConnected: { true },
            requestData: { method, params in
                if method == "mobile.terminal.input", let text = params["text"] as? String {
                    sent.append(text)
                    return try JSONSerialization.data(withJSONObject: [String: Any]())
                }
                replays += 1
                if replays == 1 { for await _ in gate.stream { break } }
                return try JSONSerialization.data(withJSONObject: [
                    "columns": 100, "rows": 30, "seq": 0, "data_b64": ""
                ])
            }
        )
        defer { session.stop(); events.finishAll(); gate.continuation.finish() }
        let relay = CloudOptimisticInputRelay()
        relay.send(.bytes(Data("ls\r".utf8)))
        session.adopt(relay)
        session.start()
        try await Self.waitUntil { replays == 1 }
        // The source Mac reports its grid while the first replay is in flight,
        // which queues a second replay behind it.
        events.send(.updated(columns: 100, rows: 30), surfaceID: surfaceID)
        try await Self.waitUntil { session.assignedGrid?.columns == 100 }
        gate.continuation.yield(())
        try await Self.waitUntil { !sent.isEmpty }
        #expect(replays == 2)
        #expect(sent == ["ls\r"])
    }

    @Test("A reserved pane keeps what was typed while its first replay failed on a live link", .timeLimit(.minutes(1)))
    func adoptedPaneKeepsInputTypedBeforeFirstAttachSticks() async throws {
        let events = DeviceLinkTerminalEvents()
        var replayFails = true
        var sent: [String] = []
        let session = Self.inputRecordingSession(
            surfaceID: surfaceID, events: events, isConnected: { true }, replayFails: { replayFails }
        ) {
            sent.append($0)
        }
        defer { session.stop(); events.finishAll() }
        let relay = CloudOptimisticInputRelay()
        relay.send(.bytes(Data("cd build\r".utf8)))
        session.adopt(relay)
        session.start()
        try await Self.waitUntil { session.phase == .detached }
        // The link to the Mac stayed up and the terminal has never attached,
        // so this is still the pane's early input for the same remote shell.
        relay.send(.bytes(Data("make\r".utf8)))
        #expect(relay.pendingCount == 2)

        replayFails = false
        session.retry()
        try await Self.waitUntil { session.phase == .attached }
        relay.send(.bytes(Data("pwd\r".utf8)))
        try await Self.waitUntil { sent.joined().hasSuffix("pwd\r") }
        #expect(sent.joined() == "cd build\rmake\rpwd\r")
    }

    @Test("A reserved pane drops its early input once the link to its Mac drops before an attach sticks", .timeLimit(.minutes(1)))
    func adoptedPaneDropsEarlyInputWhenTheLinkDropsBeforeAttach() async throws {
        let events = DeviceLinkTerminalEvents()
        var connected = true
        var replayFails = true
        var sent: [String] = []
        let session = Self.inputRecordingSession(
            surfaceID: surfaceID, events: events, isConnected: { connected }, replayFails: { replayFails }
        ) {
            sent.append($0)
        }
        defer { session.stop(); events.finishAll() }
        let relay = CloudOptimisticInputRelay()
        relay.send(.bytes(Data("cd build\r".utf8)))
        session.adopt(relay)
        session.start()
        try await Self.waitUntil { session.phase == .detached }
        #expect(relay.pendingCount == 1)

        // A Mac that restarts can restore a terminal under this surface ID with
        // a new shell, so input held for the old shell must never reach it.
        connected = false
        events.send(.linkLost, surfaceID: surfaceID)
        try await Self.waitUntil { relay.pendingCount == 0 }
        relay.send(.bytes(Data("make\r".utf8)))
        #expect(relay.pendingCount == 0)

        connected = true
        replayFails = false
        events.send(.linkReconnected, surfaceID: surfaceID)
        try await Self.waitUntil { session.phase == .attached }
        relay.send(.bytes(Data("pwd\r".utf8)))
        try await Self.waitUntil { sent.joined().hasSuffix("pwd\r") }
        #expect(sent.joined() == "pwd\r")
    }

    @Test("A reserved pane drops its early input when its first attach finds the Mac unreachable", .timeLimit(.minutes(1)))
    func adoptedPaneDropsEarlyInputWhenItsMacIsUnreachable() async throws {
        let events = DeviceLinkTerminalEvents()
        var connected = false
        var sent: [String] = []
        let session = Self.inputRecordingSession(surfaceID: surfaceID, events: events, isConnected: { connected }) {
            sent.append($0)
        }
        defer { session.stop(); events.finishAll() }
        let relay = CloudOptimisticInputRelay()
        relay.send(.bytes(Data("cd build\r".utf8)))
        session.adopt(relay)
        session.start()
        try await Self.waitUntil { session.phase == .detached }
        #expect(relay.pendingCount == 0)
        relay.send(.bytes(Data("make\r".utf8)))
        #expect(relay.pendingCount == 0)

        connected = true
        session.retry()
        try await Self.waitUntil { session.phase == .attached }
        relay.send(.bytes(Data("pwd\r".utf8)))
        try await Self.waitUntil { sent.joined().hasSuffix("pwd\r") }
        #expect(sent.joined() == "pwd\r")
    }

    @Test("A reserved pane never replays input typed after its attached Mac became unreachable", .timeLimit(.minutes(1)))
    func adoptedPaneDropsInputTypedAfterAttachedMacDisconnects() async throws {
        let events = DeviceLinkTerminalEvents()
        var connected = true
        var sent: [String] = []
        let session = Self.inputRecordingSession(surfaceID: surfaceID, events: events, isConnected: { connected }) {
            sent.append($0)
        }
        defer { session.stop(); events.finishAll() }
        let relay = CloudOptimisticInputRelay()
        relay.send(.bytes(Data("ls\r".utf8)))
        session.adopt(relay)
        session.start()
        try await Self.waitUntil { sent.joined() == "ls\r" }

        connected = false
        events.send(.linkLost, surfaceID: surfaceID)
        try await Self.waitUntil { session.phase == .detached }
        relay.send(.bytes(Data("typed while offline\r".utf8)))
        #expect(relay.pendingCount == 0)

        connected = true
        session.retry()
        try await Self.waitUntil { session.phase == .attached }
        relay.send(.bytes(Data("pwd\r".utf8)))
        try await Self.waitUntil { sent.joined().hasSuffix("pwd\r") }
        #expect(sent.joined() == "ls\rpwd\r")
    }

    @Test("A reserved pane's queued input is discarded when its mirror session stops", .timeLimit(.minutes(1)))
    func adoptedPaneDiscardsQueuedInputWhenItsSessionStops() async throws {
        let events = DeviceLinkTerminalEvents()
        let session = Self.inputRecordingSession(
            surfaceID: surfaceID, events: events, isConnected: { true }, replayFails: { true }
        ) { _ in
            Issue.record("A stopped session must not deliver held input")
        }
        defer { events.finishAll() }
        let relay = CloudOptimisticInputRelay()
        relay.send(.bytes(Data("rm -rf build\r".utf8)))
        session.adopt(relay)
        session.start()
        try await Self.waitUntil { session.phase == .detached }
        #expect(relay.pendingCount == 1)

        // Whatever owns the surface next never sees the stopped owner's bytes.
        session.stop()
        #expect(relay.pendingCount == 0)
        relay.send(.bytes(Data("typed after replacement\r".utf8)))
        #expect(relay.pendingCount == 0)
    }

    private static func inputRecordingSession(
        surfaceID: UUID,
        events: DeviceLinkTerminalEvents,
        isConnected: @escaping @MainActor @Sendable () -> Bool,
        replayFails: @escaping @MainActor @Sendable () -> Bool = { false },
        onInput: @escaping @MainActor @Sendable (String) -> Void
    ) -> DeviceTerminalMirrorSession {
        DeviceTerminalMirrorSession(
            remoteWorkspaceID: "workspace", remoteSurfaceID: surfaceID,
            events: events, isConnected: isConnected,
            requestData: { method, params in
                if method == "mobile.terminal.input", let text = params["text"] as? String {
                    onInput(text)
                    return try JSONSerialization.data(withJSONObject: [String: Any]())
                }
                if replayFails() { throw ReplayUnavailable() }
                return try JSONSerialization.data(withJSONObject: [
                    "columns": 80, "rows": 24, "seq": 0, "data_b64": ""
                ])
            }
        )
    }

    private struct ReplayUnavailable: Error {}

    private static func waitUntil(
        timeout: Duration = .seconds(5),
        _ condition: @MainActor () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline {
            try Task.checkCancellation()
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(condition())
    }

    @Test("Output overflow cannot erase the need to recover a terminal link")
    func overflowingOutputRetainsRecovery() async {
        let events = DeviceLinkTerminalEvents()
        let stream = events.stream(surfaceID: surfaceID)
        events.broadcast(.linkReconnected)
        for sequence in 0..<1_024 {
            events.send(.bytes(sequence: UInt64(sequence), data: Data([65])), surfaceID: surfaceID)
        }
        events.finishAll()
        var received: [DeviceTerminalEvent] = []
        for await event in stream { received.append(event) }
        #expect(received.count <= 512)
        #expect(received.contains {
            if case .bytes = $0 { return false }
            return true
        }, "A control or resynchronization event must survive output overflow")
    }

    @Test("Input queue overflow reports a delivery failure", .timeLimit(.minutes(5)))
    func inputOverflowIsReported() async throws {
        let failures = AsyncStream<String>.makeStream()
        defer { failures.continuation.finish() }
        let router = DeviceTerminalInputRouter(send: { _ in
            Issue.record("Oversized input must not be sent")
        }, onFailure: { error in
            failures.continuation.yield(error.localizedDescription)
        })
        defer { router.invalidate() }
        router.enqueue(.bytes(Data(repeating: 65, count: 256 * 1_024 + 1)))
        var received = failures.stream.makeAsyncIterator()
        let failure = try #require(await received.next())
        #expect(!failure.isEmpty)
    }

    @Test("Invalidating the input router cancels an in-flight send", .timeLimit(.minutes(5)))
    func invalidatingInputCancelsSend() async throws {
        let started = AsyncStream<Void>.makeStream()
        let cancelled = AsyncStream<Void>.makeStream()
        defer { started.continuation.finish(); cancelled.continuation.finish() }
        let router = DeviceTerminalInputRouter(send: { _ in
            try await withTaskCancellationHandler {
                started.continuation.yield(())
                // This is a deliberately hung transport with a watchdog;
                // success requires cancellation, never elapsed time.
                try await Task.sleep(for: .seconds(300))
            } onCancel: {
                cancelled.continuation.yield(())
            }
        }, onFailure: { _ in Issue.record("Teardown cancellation is not a delivery failure") })
        defer { router.invalidate() }
        router.enqueue(.bytes(Data("first".utf8)))
        var sends = started.stream.makeAsyncIterator()
        try #require(await sends.next() != nil)
        router.enqueue(.bytes(Data("pending".utf8)))
        router.invalidate()
        var cancellations = cancelled.stream.makeAsyncIterator()
        try #require(await cancellations.next() != nil)
    }

    @Test("Input router flushes a standalone Escape")
    func inputRouterFlushesStandaloneEscape() async throws {
        let sent = AsyncStream<Data>.makeStream()
        let router = DeviceTerminalInputRouter(send: { data in
            sent.continuation.yield(data)
        }, onFailure: { error in
            Issue.record("Standalone Escape failed to send: \(error)")
        })
        defer {
            router.invalidate()
            sent.continuation.finish()
        }
        router.enqueue(.bytes(Data([0x1B])))
        var received = sent.stream.makeAsyncIterator()
        #expect(try await received.next() == Data([0x1B]))
    }

    @Test("Input router does not flush split mirror replies as typed input")
    func inputRouterPreservesSplitMirrorRepliesAcrossCallbackGaps() async throws {
        let recorder = DeviceInputBatchRecorder()
        let router = DeviceTerminalInputRouter(send: { data in
            await recorder.append(data)
        }, onFailure: { error in
            Issue.record("Split mirror reply failed to filter: \(error)")
        })
        defer { router.invalidate() }

        router.enqueue(.bytes(Data("\u{1B}]10;rgb:ffff/ffff".utf8)))
        try await Task.sleep(for: .milliseconds(60))
        router.enqueue(.bytes(Data("/ffff\u{07}".utf8)))
        try await Task.sleep(for: .milliseconds(60))
        #expect(await recorder.batches.isEmpty)
    }

    @Test("Re-enabling an input router starts a fresh drain")
    func reenableStartsFreshDrainAfterCancellation() async throws {
        let started = AsyncStream<Void>.makeStream()
        let recorder = DeviceInputBatchRecorder()
        let router = DeviceTerminalInputRouter(send: { data in
            await recorder.append(data)
            if data == Data("first".utf8) {
                started.continuation.yield(())
                try await Task.sleep(for: .seconds(300))
            }
        }, onFailure: { error in
            Issue.record("Cancelled reconnect send failed: \(error)")
        })
        defer {
            router.invalidate()
            started.continuation.finish()
        }

        router.enqueue(.bytes(Data("first".utf8)))
        var startedIterator = started.stream.makeAsyncIterator()
        try #require(await startedIterator.next() != nil)
        router.enqueue(.bytes(Data("stale".utf8)))
        router.setEnabled(false)
        router.setEnabled(true)
        router.enqueue(.bytes(Data("new".utf8)))

        try await Task.sleep(for: .milliseconds(60))
        #expect(await recorder.batches == [Data("first".utf8), Data("new".utf8)])
    }

    @Test("Host diagnostics never appear in a device error's user-facing description")
    func hostDiagnosticsStayPrivate() {
        let diagnostic = "mobile.terminal.create secret-account@internal.invalid"
        for error in [
            DeviceLinkError.hostRejected(code: "internal", message: diagnostic),
            DeviceLinkError.malformedResponse(diagnostic)
        ] {
            #expect(error.errorDescription?.contains(diagnostic) == false)
            #expect(error.errorDescription?.isEmpty == false)
        }
    }

    @Test("terminal.bytes decodes to a sequenced byte run for its surface")
    func bytesEvent() throws {
        let decoded = try #require(DeviceTerminalEvent.decode(try envelope("terminal.bytes", [
            "surface_id": surfaceID.uuidString, "seq": 41, "data_b64": Data("hi\r\n".utf8).base64EncodedString(),
        ])))
        #expect(decoded.surfaceID == surfaceID)
        #expect(decoded.event == .bytes(sequence: 41, data: Data("hi\r\n".utf8)))
        let unsequenced = try #require(DeviceTerminalEvent.decode(try envelope("terminal.bytes", [
            "surface_id": surfaceID.uuidString, "data_b64": Data("x".utf8).base64EncodedString(),
        ])))
        #expect(unsequenced.event == .bytes(sequence: nil, data: Data("x".utf8)))
        #expect(DeviceTerminalEvent.decode(try envelope("terminal.bytes", ["surface_id": surfaceID.uuidString])) == nil, "a run without bytes is dropped")
        #expect(DeviceTerminalEvent.decode(try envelope("terminal.bytes", ["surface_id": "nope", "data_b64": "aGk="])) == nil)
    }

    @Test("Named resize events carry the host grid", arguments: ["terminal.updated", "device.terminal.grid"])
    func updatedEvent(topic: String) throws {
        let sized = try #require(DeviceTerminalEvent.decode(try envelope(topic, [
            "surface_id": surfaceID.uuidString, "columns": 132, "rows": 40,
        ])))
        #expect(sized.surfaceID == surfaceID)
        #expect(sized.event == .updated(columns: 132, rows: 40))
        let bare = try #require(DeviceTerminalEvent.decode(try envelope("terminal.updated", ["surface_id": surfaceID.uuidString])))
        #expect(bare.event == .updated(columns: nil, rows: nil))
        #expect(DeviceTerminalEvent.decode(try envelope("workspace.updated", ["surface_id": surfaceID.uuidString])) == nil)
        #expect(DeviceTerminalEvent.decode(MobileEventEnvelope(topic: "terminal.updated", payloadJSON: nil, streamID: nil)) == nil)
    }

    @Test("Terminal grid updates reject malformed dimensions")
    func rejectsMalformedGridUpdates() throws {
        let invalid: [Any] = [true, "80", 1.5, 0, -1, 65_536, NSNull()]
        for value in invalid {
            #expect(DeviceTerminalEvent.decode(try envelope("terminal.updated", [
                "surface_id": surfaceID.uuidString, "columns": value, "rows": 24
            ])) == nil)
            #expect(DeviceTerminalEvent.decode(try envelope("terminal.updated", [
                "surface_id": surfaceID.uuidString, "columns": 80, "rows": value
            ])) == nil)
        }
    }

}

private actor DeviceInputBatchRecorder {
    private(set) var batches: [Data] = []

    func append(_ data: Data) {
        batches.append(data)
    }
}
