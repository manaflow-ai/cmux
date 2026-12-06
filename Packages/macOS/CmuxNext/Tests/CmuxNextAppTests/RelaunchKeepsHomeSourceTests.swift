import Foundation
import Testing

/// cmuxterm-hq#40488: the release rollback drill found an update relaunch that left the app's
/// custom HOME. Every updater source that reopens the app through `/usr/bin/open` must take its
/// `open` options from `RelaunchHome.openArguments()`; a new relaunch path that skips it fails here.
/// The two allowed files open a different app or a first launch, not an update's relaunch of this one.
@Suite struct RelaunchKeepsHomeSourceTests {
    private static let notAnUpdateRelaunch: Set<String> = ["AppCopyPlace.swift", "SingleInstanceHandoff.swift"]

    @Test func everyUpdaterRelaunchTakesTheLaunchHome() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/CmuxNextUpdater")
        let enumerator = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        var relaunchers: [String] = []
        var missing: [String] = []
        for case let file as URL in enumerator where file.pathExtension == "swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            let opens = text.split(separator: "\n", omittingEmptySubsequences: false).contains {
                let line = $0.trimmingCharacters(in: .whitespaces)
                return !line.hasPrefix("//") && line.contains("/usr/bin/open")
            }
            guard opens, !Self.notAnUpdateRelaunch.contains(file.lastPathComponent) else { continue }
            relaunchers.append(file.lastPathComponent)
            if !text.contains("RelaunchHome.openArguments") { missing.append(file.lastPathComponent) }
        }
        // RollbackSwap's helper (the rollback, Restart to Update for an installed build, Restart cmux UI) and
        // UpdateRelaunchBehind's (an automatic install's reopen).
        #expect(relaunchers.count >= 2, "the scan found its relaunch helpers: \(relaunchers)")
        #expect(missing.isEmpty, "relaunch paths that skip RelaunchHome.openArguments: \(missing)")
    }
}
