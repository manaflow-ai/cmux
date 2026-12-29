import CmuxNextWebUpdates
import CmuxNextCompat
public import Foundation

/// The last wave's wait (``StagedUpdatePrewarm/perform``): Chromium's code-sign clone hard-links the app's executable and
/// its cleanup helper unlinks it about 1 s after quit; macOS holds the next exec of a file just unlinked ~1.4 s before
/// dyld, so the pre-warm waits for the link to go and then execs the app once more.
nonisolated extension StagedUpdatePrewarm {
    /// How long the last wave waits for the Chromium start's code-sign clone link to go (its cleanup helper unlinks
    /// it about 1 s after quit); past it the last wave runs anyway.
    public static let unlinkTimeout: Duration = .seconds(10)

    /// What ``awaitUnlinked(_:links:timeout:)`` saw (Rust's `staged_prewarm.await_unlinked`).
    public struct Unlinked: Equatable, Sendable {
        public var links: Int
        public var unlinked: Bool
        public var waitedMs: Int
    }

    /// Blocks until `executable`'s hard-link count is `links` or fewer, at most `timeout` (Rust, woken by the file's
    /// link-count change). Blocking.
    public static func awaitUnlinked(_ executable: URL, links: Int, timeout: Duration) -> Unlinked? {
        let request: [String: Any] = ["executable": executable.path, "links": links, "timeout_ms": milliseconds(timeout)]
        guard let reply = UpdaterRust.call("staged_prewarm.await_unlinked", request) as? [String: Any] else { return nil }
        return Unlinked(links: reply["links"] as? Int ?? 0, unlinked: reply["unlinked"] as? Bool ?? false,
                        waitedMs: reply["waited_ms"] as? Int ?? 0)
    }

    /// `executable`'s hard-link count, or nil. Blocking.
    static func links(_ executable: URL) -> Int? {
        (try? FileManager.checked.attributesOfItem(atPath: executable.path))?[.referenceCount] as? Int
    }
}
