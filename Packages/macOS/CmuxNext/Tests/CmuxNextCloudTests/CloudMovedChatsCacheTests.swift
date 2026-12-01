@testable import CmuxNextCloud
import Testing

/// RFD 0226: a pass over every chat tab reads the moved-chats ledger from cache. Leo's NIGHTLY 1e406d1 spent 22 of
/// 303 main-thread samples asking Rust for one tab's entry at a time, each ask re-decoding the whole ledger.
@MainActor
struct CloudMovedChatsCacheTests {
    private static func moved(_ session: String) -> CloudMovedChats.Entry {
        .init(machineID: "vm", host: "mac.local", session: session, harness: "codex",
              localRoot: "/local/\(session)", localChat: "/local/\(session)",
              remoteFolder: "/home/dev/\(session)", remoteChat: "/home/dev/\(session)")
    }

    /// Duress: N = 1, 20 and 100 Cloud tabs each make at most one `cloud_move_moved_chats` ask per pass (before: N).
    @Test(arguments: [1, 20, 100])
    func aPassOverNCloudTabsAsksAtMostOnce(tabs: Int) {
        let ledger = CloudMovedChats()
        for index in 0..<tabs { ledger.record(Self.moved("s\(index)")) }
        let before = ledger.asked
        for index in 0..<tabs { #expect(ledger.entry(host: "mac.local", session: "s\(index)") != nil) }
        #expect(ledger.entry(host: "mac.local", session: "absent") == nil)
        #expect(ledger.all().count == tabs)
        #expect(ledger.asked - before <= 1, "\(tabs) tabs asked \(ledger.asked - before) times")
    }

    /// A write changes the stored ledger, so the next read asks again and sees it.
    @Test func aWriteIsSeenOnTheNextRead() {
        let ledger = CloudMovedChats()
        ledger.record(Self.moved("a"))
        #expect(ledger.entry(host: "mac.local", session: "b") == nil)
        ledger.record(Self.moved("b"))
        #expect(ledger.entry(host: "mac.local", session: "b") != nil)
        ledger.forget(host: "mac.local", session: "a")
        #expect(ledger.entry(host: "mac.local", session: "a") == nil)
        #expect(ledger.all().map(\.session) == ["b"])
    }
}
