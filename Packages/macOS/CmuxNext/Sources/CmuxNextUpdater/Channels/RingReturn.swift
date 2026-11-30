public import Foundation

/// What picking a slower ring (Dev to Nightly) does to the build this Mac runs. Sparkle never
/// offers a lower build, so when the running build is not on the ring and the ring has nothing
/// newer, the way back is the newest build of that ring this Mac kept (a rollback swap: one
/// restart, the same settings and sessions); with none kept, the running build stays until the
/// ring reaches a newer one.
nonisolated public enum RingReturn: Equatable, Sendable {
    /// The running build is on the ring, or the ring offers a newer one: the normal update path.
    case none
    /// Restart into this kept build, the newest one on the ring.
    case goBack(KeptVersion)
    /// Nothing kept on the ring: the running build stays until the ring passes it.
    case waits

    /// Decided in Rust (`channels.ring_return`, cmux-app-ffi src/updater/channels.rs).
    /// - Parameters:
    ///   - installedBuild: the running build.
    ///   - offered: the feed's items the ring sees.
    ///   - promoted: builds the canary passed; on the Nightly ring these count as its own even
    ///     after they leave the feed.
    ///   - pulled: builds on the feed's pulled list: never a way back, whatever their verdict.
    ///   - kept: kept versions, newest first.
    public static func decide(installedBuild: String, offered: [AppcastItem], promoted: Set<String>,
                              pulled: Set<String> = [], kept: [KeptVersion]) -> RingReturn {
        let request: [String: Any] = ["installedBuild": installedBuild, "offered": offered.map(\.version),
                                      "promoted": Array(promoted), "pulled": Array(pulled), "kept": kept.map(\.build)]
        let reply = UpdaterRust.call("channels.ring_return", request) as? [String: Any]
        switch reply?["kind"] as? String {
        case "goBack":
            guard let index = reply?["index"] as? Int, kept.indices.contains(index) else { return .waits }
            return .goBack(kept[index])
        case "waits": return .waits
        default: return .none
        }
    }
}
