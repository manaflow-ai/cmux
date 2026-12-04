import CmuxMobileFeed
import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

@Suite struct ReconnectHardeningMachineTests {
    let mac = LinkMachine.Target(macID: "m1", name: "Studio", isOnline: true)

    @Test func repeatedShortLivedDropsBackOffInsteadOfTightLooping() {
        var machine = LinkMachine(transport: .wireGuard)
        _ = machine.handle(.target(mac))
        _ = machine.handle(.dialSucceeded(generation: 1, path: .direct))

        // First short-lived drop redials immediately (zero latency cost on a single blip).
        let first = machine.handle(.shortLinkDropped(generation: 1, reason: "eof"))
        #expect(first == [.close, .dial(generation: 2, macID: "m1", transport: .wireGuard)])
        #expect(machine.shortDropStreak == 1)

        // Second consecutive short-lived drop backs off (1 s).
        _ = machine.handle(.dialSucceeded(generation: 2, path: .direct))
        let second = machine.handle(.shortLinkDropped(generation: 2, reason: "eof"))
        #expect(second == [.close, .scheduleRetry(generation: 3, after: .seconds(1))])
        #expect(machine.shortDropStreak == 2)

        // Third consecutive short-lived drop backs off further (2 s).
        _ = machine.handle(.retryDue(generation: 3))
        _ = machine.handle(.dialSucceeded(generation: 4, path: .direct))
        let third = machine.handle(.shortLinkDropped(generation: 4, reason: "eof"))
        #expect(third == [.close, .scheduleRetry(generation: 5, after: .seconds(2))])
        #expect(machine.shortDropStreak == 3)

        // Stabilizing resets the streak so the next drop redials immediately again.
        _ = machine.handle(.retryDue(generation: 5))
        _ = machine.handle(.dialSucceeded(generation: 6, path: .direct))
        _ = machine.handle(.linkStabilized(generation: 6))
        #expect(machine.shortDropStreak == 0)
        let afterStable = machine.handle(.shortLinkDropped(generation: 6, reason: "eof"))
        #expect(afterStable == [.close, .dial(generation: 7, macID: "m1", transport: .wireGuard)])
    }

    @Test func dialFailedWhileMacOfflineClosesStandby() {
        var machine = LinkMachine(transport: .wireGuard)
        _ = machine.handle(.target(mac))
        _ = machine.handle(.dialSucceeded(generation: 1, path: .direct))
        // Keep link 1 as standby and start redial generation 2.
        _ = machine.handle(.probeFailed(generation: 1, reason: "timeout"))
        #expect(machine.standby == 1)
        // Presence marks the Mac offline while redial 2 is in flight.
        var offline = mac
        offline.isOnline = false
        _ = machine.handle(.target(offline))
        // Redial 2 fails: standby must be closed, not leaked.
        let effects = machine.handle(.dialFailed(generation: 2, reason: "offline"))
        #expect(effects == [.closeStandby])
        #expect(machine.standby == nil)
        #expect(machine.phase == .macOffline)
    }
}

@MainActor
@Suite struct ReconnectHardeningControllerTests {
    @Test func raceCancellationResumesImmediatelyAndCancelsTasks() async {
        let clock = LinkTestClock()
        defer { clock.stop() }
        let task = Task {
            await LinkController.race(timeout: .seconds(30), clock: clock) {
                try await Task.sleep(for: .seconds(30))
                return 42
            }
        }
        // Let the race start and arm its timer on the clock.
        for _ in 0..<20 { await Task.yield() }
        task.cancel()
        let result = await task.value
        switch result {
        case .failure(let error):
            #expect(error is CancellationError)
        case .success:
            Issue.record("Cancelled race must not succeed")
        }
    }

    @Test func rttScaledProbeTimeoutScalesOnlyOnHighRTT() async throws {
        final class HighRTTLink: MacLink, @unchecked Sendable {
            let transport: TransportKind = .wireGuard
            let states: AsyncStream<LinkState>
            let continuation: AsyncStream<LinkState>.Continuation
            let connectedPath: LinkPathKind? = .turn
            private let lock = NSLock()
            private var timeouts: [Duration] = []
            var recordedTimeouts: [Duration] { lock.withLock { timeouts } }

            init() {
                (states, continuation) = AsyncStream.makeStream()
                continuation.yield(.connected(.wireGuard, .turn, rttMillis: 500))
            }
            func openChannel(service: String, args: [String: String]) async throws -> any LinkChannel {
                throw LinkError(code: "unknown_service", message: service)
            }
            func ping() async throws -> UInt32 { 500 }
            func probe(timeout: Duration) async throws -> UInt32? {
                lock.withLock { timeouts.append(timeout) }
                return 500
            }
            func close() async { continuation.finish() }
        }
        final class HighRTTDialer: MacLinkDialer, @unchecked Sendable {
            let link = HighRTTLink()
            func dial(_ endpoint: LinkEndpoint, transport: TransportKind, accessToken: String) async throws -> any MacLink { link }
        }

        let dialer = HighRTTDialer()
        let clock = LinkTestClock()
        let controller = LinkController(transport: .wireGuard, dialer: dialer, clock: clock, beat: .off) { _ in "token" }
        defer { controller.send(.target(nil)); clock.stop() }
        controller.endpoint = { LinkEndpoint(baseURL: URL(string: "https://example.invalid")!, teamID: "t", deviceID: "d", macDeviceID: $0) }
        controller.send(.target(.init(macID: "m1", name: "Mac", isOnline: true)))
        for _ in 0..<200 where controller.phase != .connected(.wireGuard, .turn, rttMillis: 500) { await Task.yield() }
        #expect(controller.phase == .connected(.wireGuard, .turn, rttMillis: 500))
        // Trigger a foreground probe: 500 ms RTT * 6 = 3000 ms (greater than 2000 ms floor).
        controller.send(.foreground)
        for _ in 0..<200 where dialer.link.recordedTimeouts.count < 2 { await Task.yield() }
        #expect(dialer.link.recordedTimeouts.last == .milliseconds(3000))
    }

    @Test func presenceListenerForcesTokenRefreshOnRetryAndReportsDisconnect() async {
        let clock = LinkTestClock()
        var refreshFlags: [Bool] = []
        var disconnects: [String] = []

        @MainActor final class FailingSocket: PresenceSocket {
            func resume() {}
            func receive() async throws -> URLSessionWebSocketTask.Message {
                throw URLError(.userAuthenticationRequired)
            }
            func sendPing(pongReceiveHandler: @escaping @Sendable (Error?) -> Void) {}
            func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {}
        }

        let listener = PresenceListener(
            clock: clock,
            beat: .off,
            signalRequestWithRefresh: { force in
                refreshFlags.append(force)
                return URLRequest(url: URL(string: "https://presence.invalid/signal")!)
            },
            fetchMacs: { [] },
            makeSocket: { _ in FailingSocket() },
            onUpdate: { _ in }
        )
        listener.onDisconnect = { disconnects.append($0) }
        defer { listener.stop(); clock.stop() }
        listener.start()
        for _ in 0..<200 where disconnects.isEmpty { await Task.yield() }
        #expect(refreshFlags == [false])
        #expect(disconnects.count == 1)
        clock.advance(by: .seconds(2))
        for _ in 0..<200 where refreshFlags.count < 2 { await Task.yield() }
        #expect(refreshFlags == [false, true])
    }

    @Test func acpmuxDeadIdleChannelRecoversImmediatelyBeforeWaiting() async throws {
        let hub = AcpmuxHub()
        let link = MockMacLink { _, data in
            var out: [Data] = []
            for line in data.split(separator: 0x0A) {
                let obj = try! JSONSerialization.jsonObject(with: Data(line)) as! [String: Any]
                let id = obj["id"] as! Int
                let method = obj["method"] as? String ?? ""
                let result: [String: Any] = method == "_acpmux/watch" ? ["sessions": []] : ["ok": true]
                let reply = try! JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "result": result])
                out.append(reply + Data([0x0A]))
            }
            return out
        }
        hub.macLink = link
        var recovered = 0
        hub.onStall = {
            recovered += 1
            let ch = try! await link.openChannel(service: "acpmux", args: [:])
            await hub.bind(ch)
        }
        // `connection` is nil (channel died while idle), but `macLink` is still up.
        let reply = try await hub.request("_acpmux/harnesses", .object([:]))
        #expect(recovered == 1)
        #expect(reply["ok"] == .bool(true))
    }

    @Test func macNeedsYouFeedStaleLinkCloseDoesNotClobberNewerLink() async throws {
        let feedStore = FeedStore(items: [])
        let feed = MacNeedsYouFeed(store: feedStore)

        final class ControllableChannel: LinkChannel, @unchecked Sendable {
            let id: UInt32 = 1
            private let stream: AsyncStream<Data>
            private let cont: AsyncStream<Data>.Continuation
            private var iterator: AsyncStream<Data>.AsyncIterator
            init() {
                (stream, cont) = AsyncStream.makeStream()
                iterator = stream.makeAsyncIterator()
            }
            func send(_ data: Data) async throws {}
            func receive() async throws -> Data? { await iterator.next() }
            func close(code: String, reason: String) async { cont.finish() }
            func yield(_ data: Data) { cont.yield(data) }
            func finish() { cont.finish() }
        }
        final class OneChannelLink: MacLink, @unchecked Sendable {
            let transport: TransportKind = .wireGuard
            let states: AsyncStream<LinkState> = AsyncStream { $0.finish() }
            let channel = ControllableChannel()
            func openChannel(service: String, args: [String: String]) async throws -> any LinkChannel { channel }
            func ping() async throws -> UInt32 { 1 }
            func close() async {}
        }

        let oldLink = OneChannelLink()
        let newLink = OneChannelLink()
        let oldTask = Task { await feed.read(on: oldLink, macID: "m1") }
        for _ in 0..<20 { await Task.yield() }
        let newTask = Task { await feed.read(on: newLink, macID: "m1") }
        for _ in 0..<20 { await Task.yield() }
        newLink.channel.yield(Data(#"{"items":[]}"#.utf8))
        for _ in 0..<50 where !feedStore.macRequestsRead.contains("m1") { await Task.yield() }
        #expect(feedStore.macRequestsRead.contains("m1"))
        // Old link exits after new link already populated `macRequestsRead`.
        oldLink.channel.finish()
        await oldTask.value
        #expect(feedStore.macRequestsRead.contains("m1"), "Stale link close must not clear macRequestsRead")
        newLink.channel.finish()
        await newTask.value
    }

    @Test func daemonTerminalSessionStopDuringOpenClosesLeakedChannel() async throws {
        final class TrackedChannel: LinkChannel, @unchecked Sendable {
            let id: UInt32 = 1
            private let lock = NSLock()
            private var closed = false
            var isClosed: Bool { lock.withLock { closed } }
            func send(_ data: Data) async throws {}
            func receive() async throws -> Data? { nil }
            func close(code: String, reason: String) async { lock.withLock { closed = true } }
        }

        final class OpenGate: @unchecked Sendable {
            private let lock = NSLock()
            private var cont: CheckedContinuation<DaemonClient, Never>?
            var isWaiting: Bool { lock.withLock { cont != nil } }
            func wait() async -> DaemonClient {
                await withCheckedContinuation { c in lock.withLock { cont = c } }
            }
            func resume(_ client: DaemonClient) {
                let c = lock.withLock { let v = cont; cont = nil; return v }
                c?.resume(returning: client)
            }
        }

        let channel = TrackedChannel()
        let gate = OpenGate()
        let session = DaemonTerminalSession(surface: 1) {
            await gate.wait()
        }
        session.start { _ in }
        for _ in 0..<50 where !gate.isWaiting { await Task.yield() }
        session.stop()
        gate.resume(DaemonClient(channel: channel))
        for _ in 0..<100 where !channel.isClosed { await Task.yield() }
        #expect(channel.isClosed, "Channel opened after stop() must be closed instead of leaked")
    }
}
