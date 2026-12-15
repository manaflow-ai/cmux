import Foundation
import Testing
@testable import CmuxMobileTransport

/// A file's bytes open their channel on the lane for large bodies when body routing is on, and
/// on the main stream when it is off; never on the input lane or the tab on screen's.
@Suite struct BodyRoutingTests {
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

    @Test func withBodyRoutingOnFilesOpenOnTheBodyLane() async throws {
        let link = Link()
        for service in ["upload", "upload-resume", "file-preview"] {
            let channel = try await BodyRouting.open(on: link, service: service, args: [:], routed: true)
            await channel.close(code: "eof", reason: "test")
        }
        #expect(link.opens == ["body:upload", "body:upload-resume", "body:file-preview"])
    }

    @Test func withBodyRoutingOffFilesOpenOnTheMainStream() async throws {
        let link = Link()
        for service in ["upload", "upload-resume", "file-preview"] {
            let channel = try await BodyRouting.open(on: link, service: service, args: [:], routed: false)
            await channel.close(code: "eof", reason: "test")
        }
        #expect(link.opens == ["main:upload", "main:upload-resume", "main:file-preview"])
    }
}
