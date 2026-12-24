@testable import CmuxNextDevices
import CmuxNextWakeups
import Foundation
import Testing

/// Deterministic manual clock for push-window tests without touching Package.swift dependencies.
private final class PushWindowClock: Clock, @unchecked Sendable {
    struct Instant: InstantProtocol {
        var offset: Duration
        func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
        func duration(to other: Instant) -> Duration { other.offset - offset }
        static func < (lhs: Instant, rhs: Instant) -> Bool { lhs.offset < rhs.offset }
    }

    private struct Waiter {
        let id: UUID
        let deadline: Instant
        let continuation: CheckedContinuation<Void, any Error>
    }

    private let lock = NSLock()
    private var current = Instant(offset: .zero)
    private var waiters: [Waiter] = []

    var now: Instant { lock.withLock { current } }
    var minimumResolution: Duration { .zero }
    var sleeperCount: Int { lock.withLock { waiters.count } }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let ready = lock.withLock { () -> Bool in
                    if deadline <= current { return true }
                    waiters.append(Waiter(id: id, deadline: deadline, continuation: continuation))
                    return false
                }
                if ready { continuation.resume() }
            }
        } onCancel: {
            let cancelled = lock.withLock { () -> CheckedContinuation<Void, any Error>? in
                guard let idx = waiters.firstIndex(where: { $0.id == id }) else { return nil }
                return waiters.remove(at: idx).continuation
            }
            cancelled?.resume(throwing: CancellationError())
        }
    }

    func advance(by duration: Duration) {
        let due = lock.withLock { () -> [Waiter] in
            current = current.advanced(by: duration)
            let ready = waiters.filter { $0.deadline <= current }
            waiters.removeAll { $0.deadline <= current }
            return ready
        }
        for waiter in due { waiter.continuation.resume() }
    }

    func waitForSleeper(count: Int = 1) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while sleeperCount < count, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(sleeperCount >= count)
    }
}

@MainActor @Suite struct DeviceHubPushCoalescingTests {
    let me = DeviceIdentity.software()
    let peer = DeviceIdentity.software("a1b2c3d4-0000-4000-8000-000000000011")

    private func deviceListCount(_ stub: StubHub) -> Int {
        stub.requests.filter { $0.method == "GET" && $0.url.path == "/v1/devices" }.count
    }

    @Test func burstOfDevicesChangedPushesCoalescesIntoLeadingAndOneTrailingRead() async throws {
        let me = self.me, peer = self.peer
        let listed = Locked([(me, "Studio")])
        let stub = StubHub { request in
            if request.url.path == "/v1/auth/stack" { return (200, #"{"session":"hub-session","userId":"u","expiresAt":1800003600000}"#) }
            return (200, devicesJSON(listed.value))
        }
        let clock = PushWindowClock()
        let hub = DeviceHub(client: makeClient(stub, identity: me), secrets: MemoryRelaySecretStore(),
                            deviceName: "Studio", now: fixedNow, devicesPushClock: clock)
        hub.devicesPushInterval = .seconds(15)

        // Four pushes arrive in a burst: only the first reads immediately.
        await hub.handle(.push(.devicesChanged))
        listed.set([(me, "Studio"), (peer, "Mini")])
        await hub.handle(.push(.devicesChanged))
        await hub.handle(.push(.devicesChanged))
        await hub.handle(.push(.devicesChanged))
        #expect(deviceListCount(stub) == 1, "pushes inside the window must not trigger back-to-back reads")

        try await clock.waitForSleeper()
        clock.advance(by: .seconds(14))
        #expect(deviceListCount(stub) == 1, "window is still open")

        // Window ends: one trailing read fetches the latest state.
        clock.advance(by: .seconds(1))
        let deadline = ContinuousClock.now + .seconds(5)
        while deviceListCount(stub) < 2, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        await hub.devicesPushTask?.value
        #expect(deviceListCount(stub) == 2, "a burst of 4 pushes collapses into 1 leading + 1 trailing read")
        #expect(Set(hub.devices.map(\.name)) == ["Studio", "Mini"])

        // No further pushes: the next window closes quietly without another read.
        try await clock.waitForSleeper()
        clock.advance(by: .seconds(15))
        try await Task.sleep(for: .milliseconds(20))
        #expect(deviceListCount(stub) == 2)
    }

    @Test func singleDevicesChangedPushTriggersNoTrailingRead() async throws {
        let me = self.me
        let stub = StubHub { request in
            if request.url.path == "/v1/auth/stack" { return (200, #"{"session":"hub-session","userId":"u","expiresAt":1800003600000}"#) }
            return (200, devicesJSON([(me, "Studio")]))
        }
        let clock = PushWindowClock()
        let hub = DeviceHub(client: makeClient(stub, identity: me), secrets: MemoryRelaySecretStore(),
                            deviceName: "Studio", now: fixedNow, devicesPushClock: clock)
        hub.devicesPushInterval = .seconds(15)

        await hub.handle(.push(.devicesChanged))
        #expect(deviceListCount(stub) == 1)
        try await clock.waitForSleeper()
        clock.advance(by: .seconds(15))
        try await Task.sleep(for: .milliseconds(20))
        #expect(deviceListCount(stub) == 1, "a single push must not schedule an extra trailing read")
    }

    @Test func explicitRefreshStillReadsImmediatelyInsidePushWindow() async throws {
        let me = self.me
        let stub = StubHub { request in
            if request.url.path == "/v1/auth/stack" { return (200, #"{"session":"hub-session","userId":"u","expiresAt":1800003600000}"#) }
            return (200, devicesJSON([(me, "Studio")]))
        }
        let clock = PushWindowClock()
        let hub = DeviceHub(client: makeClient(stub, identity: me), secrets: MemoryRelaySecretStore(),
                            deviceName: "Studio", now: fixedNow, devicesPushClock: clock)
        hub.devicesPushInterval = .seconds(15)

        await hub.handle(.push(.devicesChanged))
        #expect(deviceListCount(stub) == 1)
        await hub.refreshDevices()
        #expect(deviceListCount(stub) == 2, "explicit refreshDevices bypasses the push pacing window")
    }

    @Test func stopCancelsPendingTrailingPushRead() async throws {
        let me = self.me
        let stub = StubHub { request in
            if request.url.path == "/v1/auth/stack" { return (200, #"{"session":"hub-session","userId":"u","expiresAt":1800003600000}"#) }
            return (200, devicesJSON([(me, "Studio")]))
        }
        let clock = PushWindowClock()
        let hub = DeviceHub(client: makeClient(stub, identity: me), secrets: MemoryRelaySecretStore(),
                            deviceName: "Studio", now: fixedNow, devicesPushClock: clock)
        hub.devicesPushInterval = .seconds(15)

        await hub.handle(.push(.devicesChanged))
        await hub.handle(.push(.devicesChanged))
        try await clock.waitForSleeper()
        hub.stop()
        clock.advance(by: .seconds(15))
        try await Task.sleep(for: .milliseconds(20))
        #expect(deviceListCount(stub) == 1, "stop must cancel any pending trailing push read")
    }

    @Test func startReadsTheListOnceWithoutDuplicating() async {
        let me = self.me
        let stub = StubHub { request in
            if request.url.path == "/v1/auth/stack" { return (200, #"{"session":"hub-session","userId":"u","expiresAt":1800003600000}"#) }
            if request.method == "POST" { return (200, #"{"device":{"id":"\#(me.id)","name":"Studio"}}"#) }
            return (200, devicesJSON([(me, "Studio")]))
        }
        let hub = DeviceHub(client: makeClient(stub, identity: me), socket: DeviceHubSocket(connector: FakeConnector([])),
                            secrets: MemoryRelaySecretStore(), deviceName: "Studio", now: fixedNow)
        await hub.start()
        try? await Task.sleep(for: .milliseconds(30))
        #expect(hub.devicesListed)
        #expect(deviceListCount(stub) == 1, "start() should issue one initial GET /v1/devices, not two concurrently")
        hub.stop()
    }

    @Test func refreshAllCoalescesImmediateUpgradeDevicesChangedPush() async throws {
        let me = self.me
        let stub = StubHub { request in
            if request.url.path == "/v1/auth/stack" { return (200, #"{"session":"hub-session","userId":"u","expiresAt":1800003600000}"#) }
            if request.url.path == "/v1/devices" { return (200, devicesJSON([(me, "Studio")])) }
            return (200, #"{"permissions":[],"relays":[]}"#)
        }
        let clock = PushWindowClock()
        let hub = DeviceHub(client: makeClient(stub, identity: me), secrets: MemoryRelaySecretStore(),
                            deviceName: "Studio", now: fixedNow, devicesPushClock: clock)
        hub.devicesPushInterval = .seconds(15)

        await hub.handle(.state(.connected))
        #expect(deviceListCount(stub) == 1)
        await hub.handle(.push(.devicesChanged))
        #expect(deviceListCount(stub) == 1, "upgrade-time devices.changed push right after refreshAll must coalesce")
    }
}
