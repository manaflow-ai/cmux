import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// A link whose measured round trip is long (about 200 kbit/s, or a busy
/// stream ahead of the pong): the Rust link asks probes to wait three round
/// trips (``MacLink/probeTimeout(floor:)``). It records the timeout each probe
/// was given and answers with traffic.
final class SlowRTTLink: MacLink, @unchecked Sendable {
    let transport: TransportKind = .wireGuard
    let states: AsyncStream<LinkState>
    private let continuation: AsyncStream<LinkState>.Continuation
    private let lock = NSLock()
    private var given: [Duration] = []
    let scaled: Duration
    var timeouts: [Duration] { lock.withLock { given } }

    init(scaled: Duration) {
        self.scaled = scaled
        (states, continuation) = AsyncStream.makeStream(of: LinkState.self)
        continuation.yield(.connected(.wireGuard, .turnTLS, rttMillis: nil))
    }

    var connectedPath: LinkPathKind? { .turnTLS }
    func openChannel(service: String, args: [String: String]) async throws -> any LinkChannel {
        throw LinkError(code: "unknown_service", message: service)
    }
    func ping() async throws -> UInt32 { 1 }
    func probeTimeout(floor: Duration) -> Duration { max(floor, scaled) }
    func probe(timeout: Duration) async throws -> UInt32? {
        lock.withLock { given.append(timeout) }
        return nil
    }
    func close() async { continuation.finish() }
}

final class SlowRTTDialer: MacLinkDialer, @unchecked Sendable {
    private let lock = NSLock()
    private var links: [SlowRTTLink] = []
    let scaled: Duration
    init(scaled: Duration) { self.scaled = scaled }
    var dials: Int { lock.withLock { links.count } }
    var first: SlowRTTLink? { lock.withLock { links.first } }

    func dial(_ endpoint: LinkEndpoint, transport: TransportKind, accessToken: String) async throws -> any MacLink {
        let link = SlowRTTLink(scaled: scaled)
        lock.withLock { links.append(link) }
        return link
    }
}

@MainActor
@Suite struct LinkSlowRTTProbeTests {
    private func run(scaled: Duration) async throws -> (SlowRTTDialer, LinkController) {
        let dialer = SlowRTTDialer(scaled: scaled)
        let clock = LinkTestClock()
        let controller = LinkController(transport: .wireGuard, dialer: dialer, clock: clock, beat: .off) { _ in "token" }
        controller.endpoint = { mac in
            LinkEndpoint(baseURL: URL(string: "https://example.invalid")!, teamID: "t", deviceID: "d", macDeviceID: mac)
        }
        let driver = LinkClockDriver(clock: clock, controller: controller)
        controller.send(.target(.init(macID: "m1", name: "Mac", isOnline: true)))
        try await pollUntil { controller.phase.isConnected }
        try await driver.settle()
        controller.send(.macSignaled)
        try await driver.settle()
        try await driver.run(until: clock.now.advanced(by: .seconds(10))) { (dialer.first?.timeouts.count ?? 0) >= 2 }
        controller.send(.target(nil))
        clock.stop()
        return (dialer, controller)
    }

    /// Leo, 2026-11-30: "and well with recent changes i was still seeing things not really
    /// connect + things flakey out + etc". The heartbeat, link-up and presence probes used
    /// fixed 1.5 to 2 s timeouts; on a 1.2 s round trip each timed out and redialed. Every
    /// probe now waits the link's RTT-scaled timeout (3.6 s here).
    @Test func probesOnASlowLinkWaitItsRoundTrips() async throws {
        let (dialer, _) = try await run(scaled: .milliseconds(3600))
        let timeouts = try #require(dialer.first?.timeouts)
        try #require(timeouts.count >= 2)
        #expect(timeouts.allSatisfy { $0 == .milliseconds(3600) }, "\(timeouts)")
        #expect(dialer.dials == 1)
    }

    /// A fast link keeps each probe's own floor (2 s link-up, 1.5 s presence).
    @Test func probesOnAFastLinkKeepTheirFloor() async throws {
        let (dialer, _) = try await run(scaled: .zero)
        let timeouts = try #require(dialer.first?.timeouts)
        try #require(timeouts.count >= 2)
        #expect(timeouts.allSatisfy { $0 <= LinkController.probeTimeout }, "\(timeouts)")
        #expect(timeouts.contains(LinkController.presenceProbeTimeout) || timeouts.contains(LinkController.foregroundProbeTimeout))
    }
}
