import CmuxMobileTerminal
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// A phone's size claim on a Mac terminal lasts only while the terminal is on
/// screen (cmux-next-ios/PROTOCOL.md, "Terminal size claims"): hidden, the
/// session releases it (`release-surface-size`) and sends no size; shown, it
/// claims its size again; stopped, it releases before its channel closes; and
/// while it claims, it refreshes the Mac's size lease (`size-lease-v1`).
@MainActor @Suite struct DaemonTerminalSizeClaimTests {
    private func session(_ daemon: FakeTerminalDaemon, channels: ChannelLog = ChannelLog()) -> DaemonTerminalSession {
        let link = MockMacLink { service, line in daemon.respond(service, line) }
        return DaemonTerminalSession.patient(surface: 7, clientInfo: ["device_kind": "iphone"]) {
            DaemonClient(channel: try await channels.open(on: link))
        }
    }

    private func commands(_ daemon: FakeTerminalDaemon, _ cmd: String) -> [[String: Any]] {
        daemon.recorded.filter { $0["cmd"] as? String == cmd }
    }

    @Test func aHiddenTerminalReleasesItsSize() async throws {
        let daemon = FakeTerminalDaemon()
        let session = session(daemon)
        session.start { _ in }
        session.resize(columns: 54, rows: 42)
        try await waitUntil { commands(daemon, "resize-surface").count == 1 }

        session.setClaimsSize(false)
        try await waitUntil { commands(daemon, "release-surface-size").count == 1 }
        #expect(commands(daemon, "release-surface-size").first?["surface"] as? Int == 7)
        // Hidden twice: one release.
        session.setClaimsSize(false)
        try await settle()
        #expect(commands(daemon, "release-surface-size").count == 1)
    }

    @Test func aHiddenTerminalSendsNoSizeAndClaimsItWhenShown() async throws {
        let daemon = FakeTerminalDaemon()
        let session = session(daemon)
        session.start { _ in }
        session.resize(columns: 54, rows: 42)
        try await waitUntil { commands(daemon, "resize-surface").count == 1 }
        session.setClaimsSize(false)
        try await waitUntil { commands(daemon, "release-surface-size").count == 1 }

        // A layout pass while hidden (rotation behind a sheet): not sent.
        session.resize(columns: 60, rows: 40)
        try await settle()
        #expect(commands(daemon, "resize-surface").count == 1)

        session.setClaimsSize(true)
        try await waitUntil { commands(daemon, "resize-surface").count == 2 }
        let claim = try #require(commands(daemon, "resize-surface").last)
        #expect(claim["cols"] as? Int == 60)
        #expect(claim["rows"] as? Int == 40)
    }

    @Test func aTerminalShownAgainClaimsTheSameSizeAgain() async throws {
        let daemon = FakeTerminalDaemon()
        let session = session(daemon)
        session.start { _ in }
        session.resize(columns: 54, rows: 42)
        try await waitUntil { commands(daemon, "resize-surface").count == 1 }
        session.setClaimsSize(false)
        // The release goes out on its own task (`releaseNow`), the claim through the outbox's: sent back to
        // back, a loaded runner may run the claim first (Linux base red: [resize, resize, release]). Hidden until
        // the Mac has the release, then shown: the order this test is about.
        try await waitUntil { commands(daemon, "release-surface-size").count == 1 }
        session.setClaimsSize(true)
        try await waitUntil { commands(daemon, "resize-surface").count == 2 }
        // Released, then claimed: in that order.
        let order = daemon.recorded.compactMap { $0["cmd"] as? String }.filter { $0 == "release-surface-size" || $0 == "resize-surface" }
        #expect(order == ["resize-surface", "release-surface-size", "resize-surface"])
    }

    /// Hidden and shown again while the release is still on its way (the link
    /// holds its write: a full send buffer, a relay): the claim waits for the
    /// release, or the Mac takes the release last and the terminal on screen
    /// has no size there. CI saw `resize, resize, release` in
    /// `aTerminalShownAgainClaimsTheSameSizeAgain`.
    @Test func aClaimWaitsForTheReleaseStillOnItsWay() async throws {
        let daemon = FakeTerminalDaemon()
        let session = DaemonTerminalSession.patient(surface: 7, clientInfo: ["device_kind": "iphone"]) {
            DaemonClient(channel: SlowWriteChannel(slow: "release-surface-size") { daemon.respond("daemon", $0) })
        }
        session.start { _ in }
        session.resize(columns: 54, rows: 42)
        try await waitUntil { commands(daemon, "resize-surface").count == 1 }
        session.setClaimsSize(false)
        session.setClaimsSize(true)
        try await waitUntil {
            commands(daemon, "resize-surface").count == 2 && commands(daemon, "release-surface-size").count == 1
        }
        let order = daemon.recorded.compactMap { $0["cmd"] as? String }.filter { $0 == "release-surface-size" || $0 == "resize-surface" }
        #expect(order == ["resize-surface", "release-surface-size", "resize-surface"])
    }

    @Test func stoppingReleasesTheSizeBeforeTheChannelCloses() async throws {
        let daemon = FakeTerminalDaemon()
        let session = session(daemon)
        session.start { _ in }
        session.resize(columns: 54, rows: 42)
        try await waitUntil { commands(daemon, "resize-surface").count == 1 }
        session.stop()
        try await waitUntil { commands(daemon, "release-surface-size").count == 1 }
    }

    @Test func aHiddenTerminalReattachesWithoutASize() async throws {
        let daemon = FakeTerminalDaemon()
        daemon.initialSize = true
        let channels = ChannelLog()
        let session = session(daemon, channels: channels)
        session.start { _ in }
        session.resize(columns: 54, rows: 42)
        try await waitUntil { session.isAttached }
        session.setClaimsSize(false)
        try await waitUntil { commands(daemon, "release-surface-size").count == 1 }

        try await linkDrops(channels, under: session, reason: "link dropped")
        channels.restoreLink()
        session.reconnect()
        try await waitUntil { session.isAttached }
        let reattach = try #require(commands(daemon, "attach-surface").last)
        #expect(reattach["cols"] == nil, "a hidden terminal's reattach claimed a size: \(reattach)")
        try await settle()
        #expect(commands(daemon, "resize-surface").count == 0)
    }

    /// Review finding: hidden while its sized attach was out, the attach's
    /// size was never released.
    @Test func aTerminalHiddenDuringItsAttachReleasesTheSizeTheAttachCarried() async throws {
        let daemon = FakeTerminalDaemon()
        daemon.initialSize = true
        nonisolated(unsafe) var hide: (@MainActor @Sendable () -> Void)?
        let link = MockMacLink { service, line in
            // The page leaves while the sized attach is on its way to the Mac.
            if String(decoding: line, as: UTF8.self).contains("\"attach-surface\""), let run = hide {
                hide = nil
                if Thread.isMainThread { MainActor.assumeIsolated { run() } } else { DispatchQueue.main.sync { MainActor.assumeIsolated { run() } } }
            }
            return daemon.respond(service, line)
        }
        let session = DaemonTerminalSession.patient(surface: 7, clientInfo: ["device_kind": "iphone"]) {
            DaemonClient(channel: try await link.openChannel(service: "daemon", args: [:]))
        }
        hide = { session.setClaimsSize(false) }
        session.resize(columns: 54, rows: 42)
        session.start { _ in }
        try await waitUntil { session.isAttached }
        let attach = try #require(commands(daemon, "attach-surface").first)
        #expect(attach["cols"] as? Int == 54, "the attach carried the size")
        try await waitUntil { commands(daemon, "release-surface-size").count == 1 }
        #expect(commands(daemon, "resize-surface").isEmpty)
    }

    @Test func theChannelOptsIntoTheSizeLease() async throws {
        let daemon = FakeTerminalDaemon()
        let session = session(daemon)
        session.start { _ in }
        try await waitUntil { session.isAttached }
        let info = try #require(commands(daemon, "set-client-info").first)
        #expect((info["capabilities"] as? [String])?.contains("size-lease-v1") == true)
        #expect(info["device_kind"] as? String == "iphone")
    }

    @Test func aShownTerminalRefreshesItsSizeLeaseAndAHiddenOneDoesNot() async throws {
        let daemon = FakeTerminalDaemon()
        daemon.sizeLease = true
        let session = session(daemon)
        session.sizeLeaseRefresh = .milliseconds(40)
        session.start { _ in }
        session.resize(columns: 54, rows: 42)
        try await waitUntil { commands(daemon, "resize-surface").count >= 3 }
        #expect(commands(daemon, "resize-surface").allSatisfy { $0["cols"] as? Int == 54 && $0["rows"] as? Int == 42 })

        session.setClaimsSize(false)
        try await waitUntil { commands(daemon, "release-surface-size").count == 1 }
        let hidden = commands(daemon, "resize-surface").count
        try await Task.sleep(for: .milliseconds(200)) // test: a window for a request that must not come; load only shortens it
        #expect(commands(daemon, "resize-surface").count == hidden, "a hidden terminal refreshed its size")
    }

    @Test func aDaemonWithoutTheLeaseGetsNoRefresh() async throws {
        let daemon = FakeTerminalDaemon()
        let session = session(daemon)
        session.sizeLeaseRefresh = .milliseconds(40)
        session.start { _ in }
        session.resize(columns: 54, rows: 42)
        try await waitUntil { commands(daemon, "resize-surface").count == 1 }
        try await Task.sleep(for: .milliseconds(200)) // test: a window for a request that must not come; load only shortens it
        #expect(commands(daemon, "resize-surface").count == 1)
    }

    private func settle() async throws {
        try await Task.sleep(for: .milliseconds(100)) // test: a window for a request that must not come; load only shortens it
    }
}

/// A `daemon` channel whose writes of one command wait before they reach the
/// Mac, as a real link's write can (a full send buffer, a relay), while a
/// later write goes out.
private final class SlowWriteChannel: LinkChannel, @unchecked Sendable {
    let id: UInt32 = 1
    private let slow: String
    private let respond: @Sendable (Data) -> [Data]
    private let continuation: AsyncStream<Data>.Continuation
    private var iterator: AsyncStream<Data>.AsyncIterator

    init(slow: String, respond: @escaping @Sendable (Data) -> [Data]) {
        self.slow = slow
        self.respond = respond
        let (stream, continuation) = AsyncStream<Data>.makeStream()
        self.continuation = continuation
        iterator = stream.makeAsyncIterator()
    }

    func send(_ data: Data) async throws {
        if String(decoding: data, as: UTF8.self).contains("\"\(slow)\"") {
            try await Task.sleep(for: .milliseconds(100)) // test: the held write; the claim must wait it out whatever its length
        }
        for reply in respond(data) { continuation.yield(reply) }
    }

    func receive() async throws -> Data? { await iterator.next() }

    func close(code: String, reason: String) async { continuation.finish() }
}
