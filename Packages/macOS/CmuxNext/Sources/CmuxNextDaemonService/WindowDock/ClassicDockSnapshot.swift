public import CmuxNextCompat
public import CmuxNextDaemon
public import CmuxNextWakeups
public import Foundation

/// Where classic cmux keeps its saved sessions (`session-<bundle>.json`), and whether it left one (cmux#74660): a
/// failed launch import says so only when classic left a session. The classic Dock itself comes into NEXT through
/// Classic import (`makeClassicDock`), never from Cmd-Opt-B (cmux#83826).
public nonisolated struct ClassicDockSnapshot: Sendable {
    public init() {}

    /// Classic's sessions folder resolved through ``BuildStatePaths`` so DEV builds stay isolated.
    public static func sessionsDirectory(
        paths: BuildStatePaths = .current,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        paths.classicSessionsDirectory(environment: environment)
    }

    /// Whether `bundle` is a classic cmux bundle identifier (delegated to ``BuildIdentity``).
    public static func isClassicBundleID(_ bundle: String) -> Bool {
        BuildIdentity.isClassicSessionBundleID(bundle)
    }

    /// Whether classic left a `session-<bundle>.json` in `sessionsDirectory` (default: this build's classic folder),
    /// read on a blocking lane of `work`. A failed launch import says so only then, so a person who never ran classic
    /// is not told an import failed.
    public static func hasSavedSession(in sessionsDirectory: URL? = nil, work: BackgroundWork) async -> Bool {
        let directory = sessionsDirectory ?? Self.sessionsDirectory()
        return (try? await work.run(.userBlocking, mayBlock: .files) { newestSessionFile(in: directory) != nil }) ?? false
    }

    private static func newestSessionFile(in directory: URL) -> URL? {
        guard let items = try? FileManager.checked.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }
        var best: (url: URL, modified: Date)?
        for url in items {
            let name = url.lastPathComponent
            guard name.hasPrefix("session-"), name.hasSuffix(".json") else { continue }
            let stem = String(name.dropFirst("session-".count).dropLast(".json".count))
            guard !stem.hasSuffix("-previous"), isClassicBundleID(stem) else { continue }
            let modified = (try? url.blockingResourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if best.map({ modified > $0.modified }) ?? true { best = (url, modified) }
        }
        return best?.url
    }
}
