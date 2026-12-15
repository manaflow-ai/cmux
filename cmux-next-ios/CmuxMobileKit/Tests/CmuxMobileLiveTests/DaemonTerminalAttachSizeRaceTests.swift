#if os(iOS) && DEBUG
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// Aziz, 2026-12-12: "The terminal sizes are being underestimated on first launch of tabs ...
/// only after toggling the keyboard does it adjust properly."
///
/// A tab's page sends its first measured grid at once (it rides the attach) and the settled one
/// 250 ms later. When the settled grid came while the attach was still on its way, the attach's
/// answer put the first grid back as the size the session holds: the settled grid never reached
/// the Mac, the session's later claims and lease renewals kept the first grid, and a full-screen
/// app drew some rows short of the composer until a keyboard toggle sent another size.
@MainActor @Suite struct DaemonTerminalAttachSizeRaceTests {
    /// The attach's replies, held until the test lets them through.
    final class HeldAttach: @unchecked Sendable {
        private let lock = NSLock()
        private var replies: [Data] = []
        private var holding = true

        var count: Int { lock.withLock { replies.count } }

        /// Holds `lines` while holding, else hands them back to send now.
        func hold(_ lines: [Data]) -> [Data] {
            lock.withLock {
                guard holding else { return lines }
                replies += lines
                return []
            }
        }

        func release() -> [Data] {
            lock.withLock {
                holding = false
                defer { replies = [] }
                return replies
            }
        }
    }

    private static func isAttach(_ line: Data) -> Bool {
        (try? JSONSerialization.jsonObject(with: line) as? [String: Any])?["cmd"] as? String == "attach-surface"
    }

    private static func sizes(_ daemon: FakeTerminalDaemon) -> [String] {
        daemon.recorded.compactMap { command in
            guard let cmd = command["cmd"] as? String, cmd == "attach-surface" || cmd == "resize-surface",
                  let columns = command["cols"] as? Int, let rows = command["rows"] as? Int else { return nil }
            return "\(cmd == "attach-surface" ? "attach" : "resize") \(columns)x\(rows)"
        }
    }

    /// The page's settled grid, asked while the attach carrying its first grid was on its way,
    /// goes to the Mac once the attach is answered, and the session keeps it (its lease renewals
    /// and a claim after the page was away carry it, not the first grid).
    @Test func aGridAskedWhileTheAttachIsOnItsWayReachesTheMac() async throws {
        let daemon = FakeTerminalDaemon()
        daemon.initialSize = true
        daemon.sizeLease = true
        let held = HeldAttach()
        let channel = FloodChannel(id: 1)
        channel.onSend = { [weak channel] line in
            let replies = daemon.respond("daemon", line)
            let now = Self.isAttach(line) ? held.hold(replies) : replies
            if !now.isEmpty { channel?.push(now) }
        }
        let session = DaemonTerminalSession.patient(surface: 7) { DaemonClient(channel: channel) }
        session.sizeLeaseRefresh = .milliseconds(50)
        // The page's first layout: its first grid, then the session starts.
        session.resize(columns: 53, rows: 33)
        session.start { _ in }
        try await waitUntil("the attach on its way") { held.count > 0 }
        // The page's settled grid, while the attach is unanswered.
        session.resize(columns: 53, rows: 40)
        channel.push(held.release())
        try await waitUntil("the attach answered") { session.isAttached }
        try await waitUntil("the settled grid reached the Mac: \(Self.sizes(daemon))", within: .seconds(10)) {
            Self.sizes(daemon).contains("resize 53x40")
        }
        #expect(Self.sizes(daemon).first == "attach 53x33")
        // The lease renewals carry the settled grid, never the first one again.
        let before = Self.sizes(daemon).count
        try await waitUntil("a lease renewal") { Self.sizes(daemon).count > before }
        #expect(Self.sizes(daemon).last == "resize 53x40", "\(Self.sizes(daemon))")
        #expect(!Self.sizes(daemon).dropFirst().contains("resize 53x33"), "\(Self.sizes(daemon))")
        // Away and back: the first size after the release is the settled grid.
        session.setClaimsSize(false)
        try await waitUntil("the release") { daemon.recorded.contains { $0["cmd"] as? String == "release-surface-size" } }
        session.setClaimsSize(true)
        func afterRelease() -> [String] {
            let commands = daemon.recorded
            guard let release = commands.lastIndex(where: { $0["cmd"] as? String == "release-surface-size" }) else { return [] }
            return commands[(release + 1)...].compactMap { command in
                guard command["cmd"] as? String == "resize-surface", let columns = command["cols"] as? Int,
                      let rows = command["rows"] as? Int else { return nil }
                return "resize \(columns)x\(rows)"
            }
        }
        try await waitUntil("the claim after the page was away") { !afterRelease().isEmpty }
        #expect(afterRelease().first == "resize 53x40", "\(Self.sizes(daemon))")
        session.stop()
    }
}
#endif
