import AppKit
import CMUXMobileCore
import CmuxIrohTransport
import CmuxMobileRPC
import CmuxTerminal
import Foundation
@preconcurrency import Network
import Testing

#if canImport(cmux_DEV)
@testable import cmux_DEV
#elseif canImport(cmux)
@testable import cmux
#endif

@MainActor
extension MobileHostAuthorizationTests {
    @Test("Combined startup status preserves the v2 installation identity", .timeLimit(.minutes(1)))
    func combinedWorkspaceStatusPreservesV2InstallationIdentity() async throws {
        let fixture = TerminalPortalTestWorkspace()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        fixture.bind(to: window)
        defer {
            fixture.tearDown()
            window.close()
            MobileHostPublicStatusCache.removeAll()
        }
        let v2DeviceID = "v2-team-installation"
        MobileHostPublicStatusCache.updateV2DeviceID(v2DeviceID)
        let transport = ScriptedMobileHostByteTransport()
        let authorization = try irohAdmissionContext()
        let task = Task {
            await MobileHostService.acceptTransport(
                transport, authorization: authorization,
                isCurrent: { true }
            )
        }
        defer { task.cancel() }
        let request = try MobileSyncFrameCodec.encodeFrame(JSONSerialization.data(withJSONObject: [
            "id": "combined", "method": "workspace.list",
            "params": ["include_host_status": true, "mac_device_id": "untrusted-input"],
        ]))
        await transport.enqueue(request)
        let combinedBuffers = await transport.waitForSentBufferCount(1)
        // Close before assertions so a failed expectation cannot leak a live reader.
        #expect(await transport.observedCloseCount() == 0)
        await transport.finishReceiving()
        await task.value

        func payload(_ data: Data) throws -> [String: Any] {
            var buffer = data
            let frame = try #require(MobileSyncFrameCodec.decodeFrames(from: &buffer).first)
            let envelope = try #require(JSONSerialization.jsonObject(with: frame) as? [String: Any])
            #expect(envelope["ok"] as? Bool == true)
            return try #require(envelope["result"] as? [String: Any])
        }
        let combined = try payload(#require(combinedBuffers.first))
        let host = try #require(combined["host_status"] as? [String: Any])
        #expect(host["mac_device_id"] as? String == v2DeviceID)
        let workspaces = try #require(combined["workspaces"] as? [[String: Any]])
        #expect(workspaces.contains { $0["id"] as? String == fixture.id.uuidString })
    }

    @Test("A Mac mirror receives a resized grid even when a render tick is coalesced globally", .timeLimit(.minutes(1)))
    func macGridResizeSurvivesGlobalRenderUpdate() async throws {
        let service = MobileHostService.shared
        service.debugResetMobileLifecycleStateForTesting()
        let observer = MobileTerminalRenderObserver.shared
        observer.stop()
        observer.start()
        let fixture = TerminalPortalGeometryFixture()
        defer {
            observer.stop()
            service.debugResetMobileLifecycleStateForTesting()
            fixture.close()
        }
        fixture.bind()
        try await fixture.requireCommit()
        let before = try #require(fixture.surface.rawSizingSample())
        let transport = RecordingMobileHostByteTransport()
        let connectionID = UUID()
        let session = MobileHostConnection(id: connectionID, transport: transport,
            authorizeRequest: { _ in nil }, onAuthorizedRequest: { _ in },
            handleRequest: { _ in .ok([:]) }, onClose: { _ in })
        let registry = MobileHostConnectionRegistry.shared
        try #require(registry.insert(session, id: connectionID, authorization: .stackBearer, limit: 4))
        await session.subscribe(streamID: "mac-resize", topics: ["terminal.updated", "device.terminal.grid"])
        await drainMobileHostMainQueue()

        fixture.anchor.setFrameSize(NSSize(width: 320, height: 200))
        fixture.portal.synchronizeHostedViewForAnchor(fixture.anchor)
        try await fixture.requireCommit()
        let after = try #require(fixture.surface.rawSizingSample())
        try #require(after.columns != before.columns || after.rows != before.rows)
        // A global post-parser tick suppresses named terminal.updated frames.
        // The Mac geometry channel must still deliver the settled dimensions.
        NotificationCenter.default.post(name: .ghosttyDidTick, object: nil)
        await drainMobileHostMainQueue()
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        var found = false
        repeat {
            let buffers = await transport.waitForSentBufferCount(1)
            for var buffer in buffers {
                for data in try MobileSyncFrameCodec.decodeFrames(from: &buffer) {
                    guard let message = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                          message["topic"] as? String == "device.terminal.grid",
                          let payload = message["payload"] as? [String: Any],
                          payload["surface_id"] as? String == fixture.surface.id.uuidString,
                          payload["columns"] as? Int == after.columns,
                          payload["rows"] as? Int == after.rows else { continue }
                    found = true
                }
            }
            if !found { await Task.yield() }
        } while !found && ContinuousClock.now < deadline
        await session.close(reason: "Mac resize regression complete")
        registry.remove(id: connectionID)
        #expect(found, "The live Mac mirror must receive its new grid without reopening or requesting phone render grids")
    }

    @Test func testMobileHostConnectionRunOwnsTransportUntilRemoteClose() async {
        let connectionID = UUID()
        let transport = GatedMobileHostByteTransport()
        let closeRecorder = MobileHostConnectionCloseRecorder()
        let session = MobileHostConnection(
            id: connectionID,
            transport: transport,
            authorizeRequest: { _ in nil },
            onAuthorizedRequest: { _ in },
            handleRequest: { _ in .ok([:]) },
            onClose: { id in
                await closeRecorder.record(id)
            }
        )

        let runTask = Task {
            await session.run()
        }
        await transport.waitUntilReceiveStarted()
        #expect(await closeRecorder.recordedIDs().isEmpty)

        await transport.finishReceiving()
        await runTask.value
        await session.close(reason: "duplicate close after remote EOF")

        #expect(await transport.observedConnectCount() == 1)
        #expect(await transport.observedCloseCount() == 1)
        #expect(await closeRecorder.recordedIDs() == [connectionID])
    }

    @Test func testMobileHostConnectionCancellationClosesTransportExactlyOnce() async {
        let connectionID = UUID()
        let transport = GatedMobileHostByteTransport()
        let closeRecorder = MobileHostConnectionCloseRecorder()
        let session = MobileHostConnection(
            id: connectionID,
            transport: transport,
            authorizeRequest: { _ in nil },
            onAuthorizedRequest: { _ in },
            handleRequest: { _ in .ok([:]) },
            onClose: { id in
                await closeRecorder.record(id)
            }
        )

        let runTask = Task {
            await session.run()
        }
        await transport.waitUntilReceiveStarted()

        runTask.cancel()
        await runTask.value
        await session.close(reason: "duplicate close after cancellation")

        #expect(await transport.observedConnectCount() == 1)
        #expect(await transport.observedCloseCount() == 1)
        #expect(await transport.observedReceiveCancellation())
        #expect(await closeRecorder.recordedIDs() == [connectionID])
    }

    @Test func testDebugTransportCloseUsesProductionClosePathAndSupportsExactSelection() async {
        let registry = MobileHostConnectionRegistry.shared
        for connection in registry.removeAll() {
            await connection.close(reason: "test setup")
        }
        let firstID = UUID()
        let secondID = UUID()
        let firstTransport = GatedMobileHostByteTransport()
        let secondTransport = GatedMobileHostByteTransport()
        let first = MobileHostConnection(
            id: firstID,
            transport: firstTransport,
            authorizeRequest: { _ in nil },
            onAuthorizedRequest: { _ in },
            handleRequest: { _ in .ok([:]) },
            onClose: { registry.remove(id: $0) }
        )
        let second = MobileHostConnection(
            id: secondID,
            transport: secondTransport,
            authorizeRequest: { _ in nil },
            onAuthorizedRequest: { _ in },
            handleRequest: { _ in .ok([:]) },
            onClose: { registry.remove(id: $0) }
        )
        #expect(registry.insert(
            first,
            id: firstID,
            authorization: .stackBearer,
            limit: 2
        ))
        #expect(registry.insert(
            second,
            id: secondID,
            authorization: .stackBearer,
            limit: 2
        ))

        let selected = await registry.debugCloseConnections(
            connectionID: firstID
        )
        #expect(selected == [firstID])
        #expect(await firstTransport.observedCloseCount() == 1)
        #expect(await secondTransport.observedCloseCount() == 0)
        #expect(registry.count == 1)

        let remaining = await registry.debugCloseConnections(connectionID: nil)
        #expect(remaining == [secondID])
        #expect(await secondTransport.observedCloseCount() == 1)
        #expect(registry.count == 0)
    }

    @Test func testNewestUsableIrohConnectionSupersedesOlderOverlap() async throws {
        // Readiness requires a nonempty workspace list. Own that workspace
        // instead of depending on windows left behind by an earlier test.
        let workspaceFixture = TerminalPortalTestWorkspace()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        workspaceFixture.bind(to: window)
        defer {
            workspaceFixture.tearDown()
            window.close()
        }
        let service = MobileHostService.shared
        service.debugResetMobileLifecycleStateForTesting()
        defer { service.debugResetMobileLifecycleStateForTesting() }
        // Keep scripted sessions out of the live host registry. Settings
        // notifications may legitimately stop the app host while this test awaits.
        let registry = MobileHostConnectionRegistry()

        let first = ScriptedMobileHostByteTransport()
        let second = ScriptedMobileHostByteTransport()
        let authorization = try irohAdmissionContext()
        let firstTask = Task {
            await MobileHostService.acceptTransport(
                first,
                authorization: authorization,
                registry: registry,
                isCurrent: { true }
            )
        }
        defer { firstTask.cancel() }
        await waitForMobileHostConnectionCount(1, in: registry)
        try await first.enqueue(Self.mobileHostStatusFrame(id: "first"))
        _ = await first.waitForSentBufferCount(1)

        let secondTask = Task {
            await MobileHostService.acceptTransport(
                second,
                authorization: authorization,
                registry: registry,
                isCurrent: { true }
            )
        }
        defer { secondTask.cancel() }
        await waitForMobileHostConnectionCount(2, in: registry)
        try await first.enqueue(Self.mobileHostStatusFrame(id: "first-delayed"))
        _ = await first.waitForSentBufferCount(2)
        #expect(registry.count == 2)
        #expect(await second.observedCloseCount() == 0)

        try await second.enqueue(Self.mobileHostStatusFrame(id: "second-status"))
        _ = await second.waitForSentBufferCount(1)
        #expect(registry.count == 2)
        #expect(await first.observedCloseCount() == 0)

        try await second.enqueue(Self.mobileHostWorkspaceListFrame(id: "second-workspaces"))
        let workspaceResponses = await second.waitForSentBufferCount(2)
        let workspaceResponse = try #require(workspaceResponses.last)
        var workspaceResponseBuffer = workspaceResponse
        let workspaceResponseFrames = try MobileSyncFrameCodec.decodeFrames(from: &workspaceResponseBuffer)
        let workspaceResponseFrame = try #require(workspaceResponseFrames.first)
        let workspaceResponseObject = try #require(
            JSONSerialization.jsonObject(with: workspaceResponseFrame) as? [String: Any]
        )
        let workspaceResponsePayload = try #require(workspaceResponseObject["result"] as? [String: Any])
        let listedWorkspaces = try #require(workspaceResponsePayload["workspaces"] as? [[String: Any]])
        try #require(listedWorkspaces.contains { $0["id"] as? String == workspaceFixture.id.uuidString })
        #expect(registry.count == 2)
        #expect(await first.observedCloseCount() == 0)

        try await second.enqueue(Self.mobileHostTerminalSubscribeFrame(id: "second-events"))
        _ = await second.waitForSentBufferCount(3)
        await waitForMobileHostConnectionCount(1, in: registry)
        try #require(registry.count == 1)
        await first.waitForCloseCount(1)

        #expect(registry.count == 1)
        #expect(await first.observedCloseCount() == 1)
        #expect(await second.observedCloseCount() == 0)

        await first.finishReceiving()
        await second.finishReceiving()
        await firstTask.value
        await secondTask.value
        for connection in registry.removeAll() {
            await connection.close(reason: "test cleanup")
        }
    }

    @Test func testMobileHostTransportStaysOpenWhenIdleAfterAdmission() async throws {
        let service = MobileHostService.shared
        service.debugResetMobileLifecycleStateForTesting()
        // Keep scripted sessions out of the live host registry. Settings
        // notifications may legitimately stop the app host while this test awaits.
        let registry = MobileHostConnectionRegistry()
        defer {
            service.debugResetMobileLifecycleStateForTesting()
        }

        let authorization = try irohAdmissionContext()
        let persistentTransport = ScriptedMobileHostByteTransport()
        let persistentTask = Task {
            await MobileHostService.acceptTransport(
                persistentTransport,
                authorization: authorization,
                registry: registry,
                isCurrent: { true }
            )
        }
        await waitForMobileHostConnectionCount(1, in: registry)
        try await persistentTransport.enqueue(Self.mobileHostStatusFrame(id: "persistent"))
        let sentAfterFirstStatus = await persistentTransport.waitForSentBufferCount(1).count
        // Exercise a subsequent request without a wall-clock sleep. If the
        // transport closes before replying, the waiter records a test failure.
        try await persistentTransport.enqueue(Self.mobileHostStatusFrame(id: "persistent-again"))
        _ = await persistentTransport.waitForSentBufferCount(sentAfterFirstStatus + 1)

        #expect(await persistentTransport.observedCloseCount() == 0)
        #expect(registry.count == 1)

        await persistentTransport.finishReceiving()
        _ = await persistentTask.value
        for connection in registry.removeAll() {
            await connection.close(reason: "test cleanup")
        }
    }

    @Test func testIrohAdmissionCanWaitForFirstRPCAfterTransportHandshake() async throws {
        let service = MobileHostService.shared
        service.debugResetMobileLifecycleStateForTesting()
        // Keep scripted sessions out of the live host registry. Settings
        // notifications may legitimately stop the app host while this test awaits.
        let registry = MobileHostConnectionRegistry()
        defer {
            service.debugResetMobileLifecycleStateForTesting()
        }

        let transport = ScriptedMobileHostByteTransport()
        let authorization = try irohAdmissionContext()
        let sessionTask = Task {
            await MobileHostService.acceptTransport(
                transport,
                authorization: authorization,
                registry: registry,
                firstFrameTimeoutNanoseconds: 0,
                isCurrent: { true }
            )
        }
        await waitForMobileHostConnectionCount(1, in: registry)

        // An unadmitted legacy connection still expires while the admitted
        // Iroh peer waits for the client to create its first RPC owner.
        let expiringTransport = ScriptedMobileHostByteTransport()
        let expiringTask = Task {
            await MobileHostService.acceptTransport(
                expiringTransport,
                authorization: .stackBearer,
                registry: registry,
                firstFrameTimeoutNanoseconds: 1_000_000,
                isCurrent: { true }
            )
        }
        await expiringTransport.waitForCloseCount(1)
        #expect(
            await expiringTask.value == CmxIrohAdmittedConnectionExit(
                lifecycle: .controlReadFailed,
                failure: .timedOut
            )
        )
        #expect(await transport.observedCloseCount() == 0)

        try await transport.enqueue(Self.mobileHostStatusFrame(id: "delayed-first-rpc"))
        _ = await transport.waitForSentBufferCount(1)
        #expect(await transport.observedCloseCount() == 0)

        await transport.finishReceiving()
        _ = await sessionTask.value
        for connection in registry.removeAll() {
            await connection.close(reason: "test cleanup")
        }
    }

    @Test func testMobileHostPublishesUsableSessionOnlyAfterWorkspaceAndEventReadiness() async throws {
        CmuxEventBus.shared.resetForTesting()
        defer { CmuxEventBus.shared.resetForTesting() }
        let transport = ScriptedMobileHostByteTransport()
        let session = MobileHostConnection(
            id: UUID(),
            transport: transport,
            authorizeRequest: { _ in nil },
            onAuthorizedRequest: { _ in },
            handleRequest: { request in
                if request.method == "workspace.list" {
                    return .ok(["workspaces": [[
                        "id": "workspace-a",
                        "title": "Ready workspace",
                    ]]])
                }
                return .ok([:])
            },
            onClose: { _ in }
        )
        let runTask = Task {
            await session.run()
        }

        await transport.enqueue(try Self.mobileHostStatusFrame(id: "admission-only"))
        _ = await transport.waitForSentBufferCount(1)
        #expect(Self.retainedUsableSessionEvents().isEmpty)

        await transport.enqueue(try Self.mobileHostWorkspaceListFrame(id: "workspace"))
        _ = await transport.waitForSentBufferCount(2)
        #expect(Self.retainedUsableSessionEvents().isEmpty)

        await transport.enqueue(try Self.mobileHostTerminalSubscribeFrame(id: "subscribe"))
        _ = await transport.waitForSentBufferCount(3)

        // Readiness is recorded after the response write; a send-count waiter
        // may resume before that actor continuation publishes the event.
        await waitForRetainedUsableSessionEvent()
        let readyEvents = Self.retainedUsableSessionEvents()
        #expect(readyEvents.count == 1)
        let payload = readyEvents.first?["payload"] as? [String: Any]
        #expect(payload?["connection_id"] as? String == session.connectionID.uuidString)
        #expect(payload?["workspace_count"] as? Int == 1)
        #expect(payload?["stream_id"] as? String == "events")
        #expect(payload?["client_id"] as? String == "phone-a")
        #expect(payload?["transport"] as? String == "control_v1")

        await transport.enqueue(try Self.mobileHostWorkspaceListFrame(id: "workspace-again"))
        _ = await transport.waitForSentBufferCount(4)
        await transport.enqueue(try Self.mobileHostTerminalSubscribeFrame(id: "subscribe-again"))
        _ = await transport.waitForSentBufferCount(5)
        #expect(Self.retainedUsableSessionEvents().count == 1)

        await transport.finishReceiving()
        await runTask.value
    }

    @Test func testMobileHostDoesNotPublishUsableSessionWithoutARealWorkspace() async throws {
        CmuxEventBus.shared.resetForTesting()
        defer { CmuxEventBus.shared.resetForTesting() }
        let transport = ScriptedMobileHostByteTransport()
        let session = MobileHostConnection(
            id: UUID(),
            transport: transport,
            authorizeRequest: { _ in nil },
            onAuthorizedRequest: { _ in },
            handleRequest: { request in
                request.method == "workspace.list"
                    ? .ok(["workspaces": []])
                    : .ok([:])
            },
            onClose: { _ in }
        )
        let runTask = Task { await session.run() }

        await transport.enqueue(try Self.mobileHostWorkspaceListFrame(id: "empty"))
        _ = await transport.waitForSentBufferCount(1)
        await transport.enqueue(try Self.mobileHostTerminalSubscribeFrame(id: "subscribe"))
        _ = await transport.waitForSentBufferCount(2)

        #expect(Self.retainedUsableSessionEvents().isEmpty)
        await transport.finishReceiving()
        await runTask.value
    }

    @Test func testMobileHostDoesNotPublishReadinessForUnsubscribedStream() async throws {
        CmuxEventBus.shared.resetForTesting()
        defer { CmuxEventBus.shared.resetForTesting() }
        let transport = ScriptedMobileHostByteTransport()
        let session = MobileHostConnection(
            id: UUID(),
            transport: transport,
            authorizeRequest: { _ in nil },
            onAuthorizedRequest: { _ in },
            handleRequest: { request in
                request.method == "workspace.list"
                    ? .ok(["workspaces": [["id": "workspace-a"]]])
                    : .ok([:])
            },
            onClose: { _ in }
        )
        let runTask = Task { await session.run() }

        await transport.enqueue(try Self.mobileHostTerminalSubscribeFrame(id: "subscribe"))
        _ = await transport.waitForSentBufferCount(1)
        await transport.enqueue(try Self.mobileHostUnsubscribeFrame(id: "unsubscribe"))
        _ = await transport.waitForSentBufferCount(2)
        await transport.enqueue(try Self.mobileHostWorkspaceListFrame(id: "workspace"))
        _ = await transport.waitForSentBufferCount(3)

        #expect(Self.retainedUsableSessionEvents().isEmpty)
        await transport.finishReceiving()
        await runTask.value
    }

    @Test func testMobileHostPublishesReadinessOnlyAfterSubscriptionAckWrites() async throws {
        CmuxEventBus.shared.resetForTesting()
        defer { CmuxEventBus.shared.resetForTesting() }
        let transport = ScriptedMobileHostByteTransport()
        await transport.failSend(number: 2)
        let session = MobileHostConnection(
            id: UUID(),
            transport: transport,
            authorizeRequest: { _ in nil },
            onAuthorizedRequest: { _ in },
            handleRequest: { request in
                request.method == "workspace.list"
                    ? .ok(["workspaces": [["id": "workspace-a"]]])
                    : .ok([:])
            },
            onClose: { _ in }
        )
        let runTask = Task { await session.run() }

        await transport.enqueue(try Self.mobileHostWorkspaceListFrame(id: "workspace"))
        _ = await transport.waitForSentBufferCount(1)
        await transport.enqueue(try Self.mobileHostTerminalSubscribeFrame(id: "subscribe"))
        await transport.waitForCloseCount(1)

        #expect(Self.retainedUsableSessionEvents().isEmpty)
        await runTask.value
    }

    private static func mobileHostStatusFrame(id: String) throws -> Data {
        try MobileSyncFrameCodec.encodeFrame(
            Data("{\"id\":\"\(id)\",\"method\":\"mobile.host.status\",\"params\":{}}".utf8)
        )
    }

    private static func mobileHostWorkspaceListFrame(id: String) throws -> Data {
        try MobileSyncFrameCodec.encodeFrame(
            Data("{\"id\":\"\(id)\",\"method\":\"workspace.list\",\"params\":{}}".utf8)
        )
    }

    private static func mobileHostTerminalSubscribeFrame(id: String) throws -> Data {
        try MobileSyncFrameCodec.encodeFrame(
            Data(
                """
                {"id":"\(id)","method":"mobile.events.subscribe","params":{"client_id":"phone-a","stream_id":"events","topics":["workspace.updated","mobile.sync.delta","terminal.render_grid"]}}
                """.utf8
            )
        )
    }

    private static func mobileHostUnsubscribeFrame(id: String) throws -> Data {
        try MobileSyncFrameCodec.encodeFrame(
            Data(
                "{\"id\":\"\(id)\",\"method\":\"mobile.events.unsubscribe\",\"params\":{\"stream_id\":\"events\"}}".utf8
            )
        )
    }

    private static func mobileHostSubscribeFrame(id: String) throws -> Data {
        try MobileSyncFrameCodec.encodeFrame(
            Data("{\"id\":\"\(id)\",\"method\":\"mobile.events.subscribe\",\"params\":{\"stream_id\":\"events\",\"topics\":[\"terminal.updated\"]}}".utf8)
        )
    }

    private static func retainedUsableSessionEvents() -> [[String: Any]] {
        CmuxEventBus.shared.retainedSnapshot().filter {
            $0["name"] as? String == "mobile.rpc.ready"
        }
    }

    private func waitForRetainedUsableSessionEvent() async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(2))
        while clock.now < deadline {
            if !Self.retainedUsableSessionEvents().isEmpty { return }
            await Task.yield()
        }
    }

    private func waitForMobileHostConnectionCount(_ expected: Int, in registry: MobileHostConnectionRegistry) async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(2))
        while clock.now < deadline {
            if registry.count == expected { return }
            await Task.yield()
        }
        Issue.record(
            "Timed out waiting for \(expected) mobile host connections; observed \(registry.count)"
        )
    }

    @Test func testTerminalRenderObserverRetainsGhosttyDemandOnlyWithTerminalSubscriber() async throws {
        let service = MobileHostService.shared
        service.debugResetMobileLifecycleStateForTesting()
        let observer = MobileTerminalRenderObserver.shared
        observer.stop()
        observer.start()
        defer {
            observer.stop()
            service.debugResetMobileLifecycleStateForTesting()
        }
        await drainMobileHostMainQueue()
        #expect(!MobileHostService.debugHasEventSubscribersForTesting(topic: "terminal.updated"))
        #expect(!observer.debugIsRetainingNotificationDemandForTesting)
        let session = MobileHostConnection(
            id: UUID(),
            connection: NWConnection(
                host: NWEndpoint.Host("127.0.0.1"),
                port: NWEndpoint.Port(rawValue: 9)!,
                using: .tcp
            ),
            authorizeRequest: { _ in nil },
            onAuthorizedRequest: { _ in },
            handleRequest: { _ in .ok([:]) },
            onClose: { _ in }
        )
        await session.subscribe(streamID: "events", topics: ["terminal.updated"])
        await drainMobileHostMainQueue()
        #expect(MobileHostService.debugHasEventSubscribersForTesting(topic: "terminal.updated"))
        #expect(observer.debugIsRetainingNotificationDemandForTesting)
        _ = await session.unsubscribe(streamID: "events")
        await drainMobileHostMainQueue()
        #expect(!MobileHostService.debugHasEventSubscribersForTesting(topic: "terminal.updated"))
        #expect(!observer.debugIsRetainingNotificationDemandForTesting)
    }
    @Test func testMobileWorkspaceListHashIncludesDisplayedDirectories() {
        let workspace = Workspace(
            title: "Mobile",
            workingDirectory: "/tmp/mobile-a",
            portOrdinal: 0
        )
        let initial = MobileWorkspaceListObserver.summaryHashForTesting(
            tabs: [workspace],
            selectedTabID: workspace.id
        )
        workspace.currentDirectory = "/tmp/mobile-b"
        let afterWorkspaceDirectory = MobileWorkspaceListObserver.summaryHashForTesting(
            tabs: [workspace],
            selectedTabID: workspace.id
        )
        #expect(initial != afterWorkspaceDirectory)
        workspace.panelDirectories[UUID()] = "/tmp/mobile-terminal"
        let afterTerminalDirectory = MobileWorkspaceListObserver.summaryHashForTesting(
            tabs: [workspace],
            selectedTabID: workspace.id
        )
        #expect(afterWorkspaceDirectory != afterTerminalDirectory)
    }
    @Test func testMobileHostConnectionDoesNotPersistUnauthorizedEventSubscription() async throws {
        let connectionID = UUID()
        let recorder = MobileHostConnectionCloseRecorder()
        let transport = RecordingMobileHostByteTransport()
        let session = MobileHostConnection(
            id: connectionID,
            transport: transport,
            authorizeRequest: { _ in
                .failure(MobileHostRPCError(code: "unauthorized", message: "no"))
            },
            onAuthorizedRequest: { _ in },
            handleRequest: { _ in .ok([:]) },
            onClose: { id in
                await recorder.record(id)
            }
        )
        let frame = try MobileSyncFrameCodec.encodeFrame(
            Data(#"{"id":"subscribe","method":"mobile.events.subscribe","params":{"stream_id":"events","topics":["terminal.updated"]}}"#.utf8)
        )
        await session.debugHandleReceiveDataForTesting(frame)
        let sent = await transport.waitForSentBufferCount(1)
        var buffer = try #require(sent.first)
        let responseData = try #require(MobileSyncFrameCodec.decodeFrames(from: &buffer).first)
        let response = try #require(JSONSerialization.jsonObject(with: responseData) as? [String: Any])
        let error = try #require(response["error"] as? [String: Any])
        #expect(error["code"] as? String == "unauthorized")
        #expect(await session.isSubscribed(to: "terminal.updated") == false)
        #expect(await recorder.recordedIDs().isEmpty)
        await session.close(reason: "test cleanup")
    }
    @Test func testMobileHostConnectionStopsBatchedFrameProcessingAfterClose() async throws {
        let connectionID = UUID()
        let requestRecorder = MobileHostConnectionRequestRecorder()
        let sessionBox = MobileHostConnectionBox()
        // Deterministic ordering signals replace the former timing race: the
        // first frame's authorize records and closes the session, then fulfills
        // `firstRecorded`. The second frame's authorize blocks on `secondGate`
        // (held until close is confirmed) instead of a fixed 100ms sleep, so the
        // close provably lands before the second frame can proceed.
        let firstRecorded = AsyncTestSignal()
        let secondAuthorizeStarted = AsyncTestSignal()
        let secondAuthorizeFinished = AsyncTestSignal()
        let secondGate = SendableSemaphore(value: 0)
        let connection = NWConnection(
            host: NWEndpoint.Host("127.0.0.1"),
            port: NWEndpoint.Port(rawValue: 9)!,
            using: .tcp
        )
        let session = MobileHostConnection(
            id: connectionID,
            connection: connection,
            authorizeRequest: { request in
                if request.id as? String == "second" {
                    secondAuthorizeStarted.fulfill()
                    secondGate.wait()
                    secondAuthorizeFinished.fulfill()
                }
                return nil
            },
            onAuthorizedRequest: { request in
                guard request.id as? String == "first" else { return }
                // Ensure the second request has entered authorization before
                // closing, otherwise task scheduling can close the actor before
                // the second authorization publishes its start signal.
                try? await secondAuthorizeStarted.wait()
                await requestRecorder.record(request)
                await sessionBox.close(reason: "test close after first batched frame")
                firstRecorded.fulfill()
            },
            handleRequest: { _ in .ok([:]) },
            onClose: { _ in }
        )
        await sessionBox.set(session)
        let firstFrame = try MobileSyncFrameCodec.encodeFrame(
            Data(#"{"id":"first","method":"workspace.list","params":{}}"#.utf8)
        )
        let secondFrame = try MobileSyncFrameCodec.encodeFrame(
            Data(#"{"id":"second","method":"terminal.input","params":{"text":"should-not-run"}}"#.utf8)
        )
        var batch = Data()
        batch.append(firstFrame)
        batch.append(secondFrame)
        await session.debugHandleReceiveDataForTesting(batch)
        // Wait for the first frame to record and close the connection, then
        // confirm the second frame's authorize is in flight before releasing it.
        try await firstRecorded.wait()
        try await secondAuthorizeStarted.wait()
        secondGate.signal()
        try await secondAuthorizeFinished.wait()
        // After the second authorize returns, `respond` re-checks `isClosed`
        // synchronously and drops the frame without recording it. An
        // actor-isolated round-trip flushes that synchronous tail so the
        // recorder reflects the final, settled state.
        _ = await session.isSubscribed(to: "terminal.updated")
        let recordedMethods = await requestRecorder.recordedMethods()
        #expect(recordedMethods == ["workspace.list"])
    }
    @Test func testMobileHostConnectionProcessesLargeBatchWithoutDisconnecting() async throws {
        let transport = RecordingMobileHostByteTransport()
        let invocationRecorder = MobileHostAuthorizationInvocationRecorder()
        let session = MobileHostConnection(
            id: UUID(),
            transport: transport,
            authorizeRequest: { _ in
                await invocationRecorder.record()
                return nil
            },
            onAuthorizedRequest: { _ in },
            handleRequest: { _ in .ok([:]) },
            onClose: { _ in }
        )
        let frame = try MobileSyncFrameCodec.encodeFrame(
            Data(#"{"id":"bounded","method":"workspace.list","params":{}}"#.utf8)
        )
        var batch = Data()
        for _ in 0...MobileHostRPCWorkQuota.recommendedMaximumConcurrentRequestCount {
            batch.append(frame)
        }

        await session.debugHandleReceiveDataForTesting(batch)

        let responses = await transport.waitForSentBufferCount(
            MobileHostRPCWorkQuota.recommendedMaximumConcurrentRequestCount + 1
        )
        #expect(responses.count == MobileHostRPCWorkQuota.recommendedMaximumConcurrentRequestCount + 1)
        #expect(await transport.observedCloseCount() == 0)
        await session.close(reason: "test complete")
    }
    @Test func testMobileHostAcceptsCoalescedTailOfMaximumSizeFrame() async throws {
        let transport = RecordingMobileHostByteTransport()
        let session = MobileHostConnection(
            id: UUID(), transport: transport,
            authorizeRequest: { _ in nil },
            onAuthorizedRequest: { _ in },
            handleRequest: { _ in .ok([:]) },
            onClose: { _ in }
        )
        var payload = Data(#"{"id":"large","method":"workspace.list","params":{}}"#.utf8)
        payload.append(Data(repeating: 0x20, count: MobileSyncFrameCodec.defaultMaximumFrameByteCount - payload.count))
        let frame = try MobileSyncFrameCodec.encodeFrame(payload)
        await session.debugHandleReceiveDataForTesting(Data(frame.dropLast()))
        var tail = Data(frame.suffix(1))
        tail.append(try MobileSyncFrameCodec.encodeFrame(
            Data(#"{"id":"following","method":"workspace.list","params":{}}"#.utf8)
        ))
        await session.debugHandleReceiveDataForTesting(tail)
        try #require(await transport.observedCloseCount() == 0)
        #expect(await transport.waitForSentBufferCount(2).count == 2)
        await session.close(reason: "test complete")
    }

    // MARK: - Advertised mobile host capabilities
    @Test func testMobileHostAdvertisesWorkspaceActionCapabilities() {
        let capabilities = MobileHostService.mobileHostCapabilities
        #expect(capabilities.contains("workspace.actions.v1"))
        #expect(capabilities.contains("workspace.metadata.v1"))
        #expect(capabilities.contains("workspace.read_state.v1"))
        #expect(capabilities.contains("workspace.close.v1"))
        #expect(capabilities.contains("workspace.move.v1"))
        #expect(capabilities.contains("workspace.group_actions.v1"))
        #expect(capabilities.contains("workspace.surfaces.v1"))
        #expect(capabilities.contains("surface.focus.v1"))
        #expect(capabilities.contains("panel.artifact.v1"))
        #expect(Set(capabilities).isSuperset(of: [
            "chief.open",
            "chief.send",
            "chief.status",
            "chief.conversations",
            "chief.read",
            "chief.mark_read",
            "chief.stop",
        ]))
        #expect(Set(capabilities).isSuperset(of: [
            "workspace.task_create.v1",
            MobileHostService.terminalInputOrderedCapability,
            MobileHostService.caffeineControlCapability,
            "terminal.render_grid.v1",
            "notification.feed.v1",
        ]))
    }
    @Test("Mobile Chief dispatch reuses the validated parser")
    func mobileChiefDispatchReusesValidatedParser() async throws {
        let missingText = await TerminalController.shared.mobileHostHandleRPC(
            MobileHostRPCRequest(
                id: "chief-send",
                method: "chief.send",
                params: [:],
                auth: nil
            )
        )
        guard case let .failure(error) = missingText else {
            Issue.record("Expected chief.send without text to fail validation")
            return
        }
        #expect(error.code == "invalid_params")

        let unknown = await TerminalController.shared.mobileHostHandleRPC(
            MobileHostRPCRequest(
                id: "chief-unknown",
                method: "chief.not_a_method",
                params: [:],
                auth: nil
            )
        )
        guard case let .failure(error) = unknown else {
            Issue.record("Expected an unknown chief method to fail")
            return
        }
        #expect(error.code == "method_not_found")
    }

    @Test func testWorkspaceChangesCapabilityFollowsFeatureFlag() {
        let enabled = MobileHostService.mobileHostCapabilities(includingWorkspaceChanges: true)
        let disabled = MobileHostService.mobileHostCapabilities(includingWorkspaceChanges: false)

        #expect(enabled.contains(MobileHostService.workspaceChangesCapability))
        #expect(!disabled.contains(MobileHostService.workspaceChangesCapability))
        // The flag removes exactly the one capability and nothing else.
        #expect(
            enabled.filter { $0 != MobileHostService.workspaceChangesCapability } == disabled
        )
    }

    @Test func testTaskComposerCapabilitiesFollowFeatureFlag() {
        let enabled = MobileHostService.mobileHostCapabilities(
            includingWorkspaceChanges: true,
            includingTaskComposer: true
        )
        let disabled = MobileHostService.mobileHostCapabilities(
            includingWorkspaceChanges: true,
            includingTaskComposer: false
        )
        let taskCapabilities: Set<String> = [
            MobileHostService.taskCreateCapability,
            MobileHostService.taskAttachmentCapability,
            MobileHostService.taskModelsCapability,
            MobileHostService.taskDirectoryBrowseCapability,
            MobileHostService.taskDirectorySearchCapability,
            MobileHostService.taskDirectorySearchV2Capability,
        ]

        #expect(taskCapabilities.isSubset(of: Set(enabled)))
        #expect(Set(disabled).isDisjoint(with: taskCapabilities))
        #expect(enabled.filter { !taskCapabilities.contains($0) } == disabled)
    }

    @Test @MainActor func testMobileWorkspaceChangesFlagDefaultsAndRemoteValue() {
        let suiteName = "cmux-tests-mobile-changes-flag-\(UUID().uuidString)"
        let defaults = UserDefaults(testSuiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var remoteValue: Any?
        let flags = CmuxFeatureFlags(
            defaults: defaults,
            remoteFlagValueProvider: { _ in remoteValue }
        )

        // Without a remote value the per-build default applies (DEBUG on for
        // dogfood, Release off); tests compile DEBUG.
        #expect(flags.isMobileWorkspaceChangesEnabled)

        remoteValue = false
        flags.applyLoadedFlags()
        #expect(!flags.isMobileWorkspaceChangesEnabled)

        remoteValue = true
        flags.applyLoadedFlags()
        #expect(flags.isMobileWorkspaceChangesEnabled)
    }

    @Test @MainActor func testMobileTaskComposerFlagDefaultsOnAndCanDisableRemotely() {
        let suiteName = "cmux-tests-mobile-task-composer-flag-\(UUID().uuidString)"
        let defaults = UserDefaults(testSuiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var remoteValue: Any?
        let flags = CmuxFeatureFlags(
            defaults: defaults,
            remoteFlagValueProvider: { key in
                key == CmuxFeatureFlags.mobileTaskComposerFlag.key ? remoteValue : nil
            }
        )

        #expect(flags.isMobileTaskComposerEnabled)

        remoteValue = false
        flags.applyLoadedFlags()
        #expect(!flags.isMobileTaskComposerEnabled)

        remoteValue = true
        flags.applyLoadedFlags()
        #expect(flags.isMobileTaskComposerEnabled)
    }

    // MARK: - Mobile workspace.action sub-action gate
    @Test func testMobileWorkspaceActionGateAllowsIdentityAndReadStateActions() {
        for action in [
            "pin", "unpin", "rename",
            "set_description", "clear_description", "set_color", "clear_color",
            "mark_read", "mark_unread",
            "PIN", "UnPin", "RENAME", "SET_DESCRIPTION", "CLEAR_COLOR", "MARK_READ", "Mark_Unread",
        ] {
            #expect(
                TerminalController.mobileAllowsWorkspaceAction(action),
                "mobile workspace.action '\(action)' should be allowed"
            )
        }
        for action in [
            "move_up", "move-down", "move_top",
            "close_others", "close_above", "close_below",
            "clear_name", "close", "self_destruct", "",
        ] {
            #expect(
                !TerminalController.mobileAllowsWorkspaceAction(action),
                "mobile workspace.action '\(action)' must be rejected"
            )
        }
        #expect(!TerminalController.mobileAllowsWorkspaceAction(nil))
        #expect(TerminalController.mobileWorkspaceActionKey(" SET-DESCRIPTION ") == "set_description")
    }
}

private actor GatedMobileHostByteTransport: CmxByteTransport {
    private let receiveStartedStream: AsyncStream<Void>
    private let receiveStartedContinuation: AsyncStream<Void>.Continuation
    private var receiveContinuation: CheckedContinuation<Data?, Never>?
    private var connectCount = 0
    private var closeCount = 0
    private var receiveCancellationObserved = false

    init() {
        let receiveStarted = AsyncStream<Void>.makeStream()
        receiveStartedStream = receiveStarted.stream
        receiveStartedContinuation = receiveStarted.continuation
    }

    func connect() {
        connectCount += 1
    }

    func receive() async -> Data? {
        receiveStartedContinuation.yield()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    receiveCancellationObserved = true
                    continuation.resume(returning: nil)
                    return
                }
                receiveContinuation = continuation
            }
        } onCancel: {
            Task {
                await self.cancelReceive()
            }
        }
    }

    func send(_: Data) {}

    func close() {
        closeCount += 1
        receiveContinuation?.resume(returning: nil)
        receiveContinuation = nil
        receiveStartedContinuation.finish()
    }

    func waitUntilReceiveStarted() async {
        for await _ in receiveStartedStream {
            return
        }
    }

    func finishReceiving() {
        receiveContinuation?.resume(returning: nil)
        receiveContinuation = nil
    }

    func observedConnectCount() -> Int {
        connectCount
    }

    func observedCloseCount() -> Int {
        closeCount
    }

    func observedReceiveCancellation() -> Bool {
        receiveCancellationObserved
    }

    private func cancelReceive() {
        receiveCancellationObserved = true
        receiveContinuation?.resume(returning: nil)
        receiveContinuation = nil
    }
}

private actor ScriptedMobileHostByteTransport: CmxByteTransport {
    private enum Failure: Error {
        case scriptedSend
    }

    private var receiveQueue: [Data?] = []
    private var receiveWaiter: CheckedContinuation<Data?, Never>?
    private var sent: [Data] = []
    private var closeCount = 0
    private var failedSendNumbers: Set<Int> = []
    private var sendCount = 0
    private var sentWaiters: [(count: Int, continuation: CheckedContinuation<[Data], Never>)] = []
    private var closeWaiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []

    func connect() async throws {}

    func receive() async throws -> Data? {
        if !receiveQueue.isEmpty {
            return receiveQueue.removeFirst()
        }
        return await withCheckedContinuation { receiveWaiter = $0 }
    }

    func send(_ data: Data) async throws {
        sendCount += 1
        if failedSendNumbers.contains(sendCount) {
            throw Failure.scriptedSend
        }
        sent.append(data)
        let ready = sentWaiters.filter { sent.count >= $0.count }
        sentWaiters.removeAll { sent.count >= $0.count }
        for waiter in ready {
            waiter.continuation.resume(returning: sent)
        }
    }

    func close() async {
        closeCount += 1
        let pendingSentWaiters = sentWaiters
        sentWaiters.removeAll()
        for waiter in pendingSentWaiters {
            waiter.continuation.resume(returning: sent)
        }
        let ready = closeWaiters.filter { closeCount >= $0.count }
        closeWaiters.removeAll { closeCount >= $0.count }
        for waiter in ready {
            waiter.continuation.resume()
        }
        receiveWaiter?.resume(returning: nil)
        receiveWaiter = nil
    }

    func enqueue(_ data: Data) {
        if let receiveWaiter {
            self.receiveWaiter = nil
            receiveWaiter.resume(returning: data)
        } else {
            receiveQueue.append(data)
        }
    }

    func finishReceiving() {
        if let receiveWaiter {
            self.receiveWaiter = nil
            receiveWaiter.resume(returning: nil)
        } else {
            receiveQueue.append(nil)
        }
    }

    func waitForSentBufferCount(_ count: Int) async -> [Data] {
        let buffers: [Data]
        if sent.count >= count || closeCount > 0 {
            buffers = sent
        } else {
            buffers = await withCheckedContinuation { continuation in
                sentWaiters.append((count, continuation))
            }
        }
        #expect(buffers.count >= count, "Transport closed before the expected response was sent")
        return buffers
    }

    func observedCloseCount() -> Int { closeCount }

    func failSend(number: Int) {
        failedSendNumbers.insert(number)
    }

    func waitForCloseCount(_ count: Int) async {
        if closeCount >= count {
            return
        }
        await withCheckedContinuation { continuation in
            closeWaiters.append((count, continuation))
        }
    }
}
