import Darwin
import Foundation
import Testing
@testable import CmuxNextAgentPane

/// 2026-12-06: a live swap left an ad-hoc build in a Team-signed app's bin folder, so the app's
/// launcher refused to start its daemon (`untrustedExecutable`). Each daemon that came up anyway held
/// another launch's person key, and the app stopped it (`_acpmux/shutdown`, "person key: acpmux has
/// another launch's person key") although it could start no replacement: eight stops in twelve
/// minutes, every agent interrupted each time. Now a daemon is stopped for its key only when this
/// launch could start the one that replaces it (make before break, RFD 0082).
@Suite(.serialized, .timeLimit(.minutes(3)))
struct AcpmuxHandOffMakeBeforeBreakTests {
    @Test func aFileTheLauncherRefusesCannotReplaceADaemon() throws {
        let file = URL(fileURLWithPath: "/tmp/mbb-\(UUID().uuidString.prefix(8))")
        try "#!/bin/sh\n".write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        #expect(AcpmuxPersonKey.unlaunchableReason(file, isTrusted: { _ in true }) == nil)
        #expect(AcpmuxPersonKey.unlaunchableReason(file, isTrusted: { _ in false })?.contains("team") == true)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        #expect(AcpmuxPersonKey.unlaunchableReason(file, isTrusted: { _ in true })?.contains("not an executable") == true)
        #expect(AcpmuxPersonKey.unlaunchableReason(file.appendingPathExtension("gone"), isTrusted: { _ in true }) != nil)
    }

    /// Another launch's daemon (its own key, agent hosts running) answers; this launch's bundled
    /// acpmux can no longer be started. The lookup leaves that daemon running and stops nothing.
    /// Before, it shut the daemon down and then could not start its own.
    @Test(.enabled(if: SameTreeAcpmuxBinary.url != nil, "needs the same-tree cmux-tui"))
    func aDaemonIsNotStoppedForItsKeyWhenNoReplacementCanStart() async throws {
        let fixture = try AcpmuxHandOffLoopTests.Fixture()
        let theirs = try await fixture.startOtherLaunchesDaemon(owner: nil)
        // The running daemon keeps the file it mapped; this launch's launcher can no longer run it.
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: fixture.environment.executable.path)
        let daemons = AcpmuxLocalDaemons()
        for _ in 1...3 {
            // Each pane's lookup is a new host; whatever it throws, it must not stop the daemon.
            _ = try? await AcpmuxHost(daemons: daemons, environment: fixture.environment).prewarm()
        }
        let serving = await fixture.servingPid()
        let stops = fixture.stops()
        let log = fixture.log()
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fixture.environment.executable.path)
        await fixture.remove()
        #expect(serving == theirs, "the daemon was stopped although no replacement could start (\(theirs) -> \(String(describing: serving)))\n--- daemon.log\n\(log)")
        #expect(stops == 0, "the home's daemon was stopped \(stops) times\n--- daemon.log\n\(log)")
    }
}
