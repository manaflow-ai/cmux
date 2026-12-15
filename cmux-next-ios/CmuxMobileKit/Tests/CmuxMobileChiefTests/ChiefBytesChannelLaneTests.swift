import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileChief

/// Chief's attachment bytes (a picture going up, a photo read) travel on their own `chief`
/// channel. Pair run V9 (2026-12-14) saw it on the main stream with body routing on and off:
/// there it ranks with the other chats and the list's deltas, ahead of other media. With body
/// routing on it opens on the lane for large bodies.
@Suite struct ChiefBytesChannelLaneTests {
    /// A link that records which kind of channel each open asked for.
    final class Link: MacLink, @unchecked Sendable {
        let inner = MockMacLink()
        private let lock = NSLock()
        private var seen: [String] = []
        var opens: [String] { lock.withLock { seen } }
        var transport: TransportKind { inner.transport }
        var states: AsyncStream<LinkState> { inner.states }
        var connectedPath: LinkPathKind? { inner.connectedPath }
        var hasInputLane: Bool { true }
        private func open(_ kind: String, _ service: String, _ args: [String: String]) async throws -> any LinkChannel {
            lock.withLock { seen.append(kind + ":" + service) }
            return try await inner.openChannel(service: service, args: args)
        }
        func openChannel(service: String, args: [String: String]) async throws -> any LinkChannel {
            try await open("main", service, args)
        }
        func openInputChannel(service: String, args: [String: String]) async throws -> any LinkChannel {
            try await open("input", service, args)
        }
        func openChatChannel(service: String, args: [String: String]) async throws -> any LinkChannel {
            try await open("chat", service, args)
        }
        func openBodyChannel(service: String, args: [String: String]) async throws -> any LinkChannel {
            try await open("body", service, args)
        }
        func ping() async throws -> UInt32 { 1 }
        func close() async {}
    }

    @Test func withBodyRoutingOnChiefsBytesOpenOnTheBodyLane() async throws {
        let link = Link()
        let client = try await ChiefDaemonBackend.bytesChannel(on: link, routed: true)()
        await client.close()
        #expect(link.opens == ["body:chief"])
    }

    @Test func withBodyRoutingOffChiefsBytesStayOnTheMainStream() async throws {
        let link = Link()
        let client = try await ChiefDaemonBackend.bytesChannel(on: link, routed: false)()
        await client.close()
        #expect(link.opens == ["main:chief"])
    }
}
