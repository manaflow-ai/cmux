import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// A terminal's output channel opens on the stream of the tab on screen when lane routing is
/// on, and on the main stream when it is off.
@Suite struct TerminalOutputLaneTests {
    /// A link that records which kind of channel each open asked for.
    final class Link: MacLink, @unchecked Sendable {
        let inner = MockMacLink()
        private let lock = NSLock()
        private var seen: [String] = []
        var opens: [String] { lock.withLock { seen } }
        var transport: CmuxMobileTransport.TransportKind { inner.transport }
        var states: AsyncStream<LinkState> { inner.states }
        var connectedPath: LinkPathKind? { inner.connectedPath }
        func openChannel(service: String, args: [String: String]) async throws -> any LinkChannel {
            lock.withLock { seen.append("main:" + service) }
            return try await inner.openChannel(service: service, args: args)
        }
        func openChatChannel(service: String, args: [String: String]) async throws -> any LinkChannel {
            lock.withLock { seen.append("chat:" + service) }
            return try await inner.openChannel(service: service, args: args)
        }
        func ping() async throws -> UInt32 { 1 }
        func close() async {}
    }

    @Test func withLaneRoutingOnATerminalsOutputOpensOnTheLaneOfTheTabOnScreen() async throws {
        let link = Link()
        let channel = try await TerminalOutputLane.open(on: link, args: [:], routed: true)
        await channel.close(code: "eof", reason: "test")
        #expect(link.opens == ["chat:daemon"])
    }

    @Test func withLaneRoutingOffATerminalsOutputOpensOnTheMainStream() async throws {
        let link = Link()
        let channel = try await TerminalOutputLane.open(on: link, args: [:], routed: false)
        await channel.close(code: "eof", reason: "test")
        #expect(link.opens == ["main:daemon"])
    }
}
