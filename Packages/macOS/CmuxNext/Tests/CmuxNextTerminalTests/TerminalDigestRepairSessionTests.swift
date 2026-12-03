import AppKit
import CmuxNextDesignTokens
@testable import CmuxNextTerminal
import Foundation
import Testing

/// T7 (digest self-repair) through the real session and Ghostty surfaces: a mirror fed other bytes than the
/// owner's screen holds asks for exactly one `digest_mismatch` snapshot when the owner's idle digest arrives, and
/// none when its screen matches or `terminal.digestRepair` is off. The owner's digest is a second real surface's
/// (`ghostty_surface_screen_digest`), which computes what the daemon's libghostty-vt does for the same bytes.
@MainActor @Suite(.serialized)
struct TerminalDigestRepairSessionTests {
    private static let ownerBytes = Data("hello world\r\nline two\r\n$ ".utf8)
    /// One cell differs from the owner's ("wXrld"): the drift a lost or misapplied frame leaves.
    private static let driftedBytes = Data("hello wXrld\r\nline two\r\n$ ".utf8)

    /// A mirror session over a scripted IO, at a locked 40x6 grid, after `bytes` were parsed. `handled` counts the
    /// digests the session took up (each reads the switch once).
    private static func session(_ bytes: Data, repair: Bool = true) async throws
        -> (TerminalSession, ScriptedTerminalIO, Counter) {
        _ = NSApplication.shared
        _ = GhosttyRuntime.shared
        let io = ScriptedTerminalIO()
        let session = TerminalSession(io: io, ownsGeometry: false)
        let handled = Counter()
        session.digestRepair.enabled = { handled.value += 1; return repair }
        try #require(session.surfaceView.surface != nil, "libghostty created no surface")
        io.send(.resize(cols: 40, rows: 6))
        io.send(.output(bytes))
        try await waitUntil { session.surfaceHasContent }
        await session.surfaceView.lane?.drained()
        return (session, io, handled)
    }

    @MainActor final class Counter { var value = 0 }

    /// Waits until `condition` holds (the session's event loop and its writer task are asynchronous), failing after
    /// 10 s.
    private static func waitUntil(_ condition: @MainActor () -> Bool,
                                  sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("timed out", sourceLocation: sourceLocation)
                return
            }
            try await Task.sleep(for: .milliseconds(10)) // test: polls a condition, with a deadline
        }
    }

    /// Sends `digest` and waits until the session took it up, compared it when `compared` (the switch is on and
    /// the probe has not given up), and anything it asked for reached the IO through the writer task.
    private static func deliver(_ digest: TerminalScreenDigestScreen, to session: TerminalSession,
                                _ io: ScriptedTerminalIO, _ handled: Counter, compared: Bool = true) async throws {
        let before = handled.value
        let checks = session.digestRepair.rule.checks
        let repairs = session.digestRepair.rule.repairs
        io.send(.screenDigest(digest))
        try await waitUntil { handled.value > before }
        if compared { try await waitUntil { session.digestRepair.rule.checks > checks } }
        if session.digestRepair.rule.repairs > repairs {
            try await waitUntil { io.resyncs.count >= session.digestRepair.rule.repairs }
        }
    }

    private static func digest(of session: TerminalSession) async throws -> TerminalScreenDigestScreen {
        let lane = try #require(session.surfaceView.lane)
        return try #require(await lane.read { TerminalDigestRepair.readScreenDigest($0, capacity: 64) })
    }

    @Test func aDriftedMirrorAsksForOneDigestMismatchSnapshot() async throws {
        let (owner, ownerIO, _) = try await Self.session(Self.ownerBytes)
        defer { ownerIO.finish(); owner.close() }
        let (mirror, io, handled) = try await Self.session(Self.driftedBytes)
        defer { io.finish(); mirror.close() }
        let ownerDigest = try await Self.digest(of: owner)
        #expect(ownerDigest.rows == 6 && ownerDigest.columns == 40)
        // The two real surfaces differ in exactly row 0.
        let mirrorDigest = try await Self.digest(of: mirror)
        #expect(TerminalScreenDigestCheck.compare(mac: mirrorDigest, daemon: ownerDigest)?.rows == [0])

        try await Self.deliver(ownerDigest, to: mirror, io, handled)
        #expect(io.resyncs == [.digestMismatch])
        #expect(mirror.digestRepair.rule.repairs == 1)
        #expect(mirror.diagnosticFields(mirror.diagnostics)["digest_repairs"] as? Int == 1)

        // The next idle digest within 5 s asks for nothing more.
        try await Self.deliver(ownerDigest, to: mirror, io, handled)
        #expect(mirror.digestRepair.rule.checks == 2)
        #expect(io.resyncs == [.digestMismatch])
    }

    /// The digest is compared behind the output sent before it in the same burst: the lane reads the surface after
    /// it parsed those bytes, so a mirror that is only behind (not drifted) is not repaired.
    @Test func theDigestIsComparedBehindTheOutputBeforeIt() async throws {
        let tail = Data("more output".utf8)
        let (owner, ownerIO, _) = try await Self.session(Self.ownerBytes + tail)
        defer { ownerIO.finish(); owner.close() }
        let (mirror, io, handled) = try await Self.session(Self.ownerBytes)
        defer { io.finish(); mirror.close() }
        let ownerDigest = try await Self.digest(of: owner)
        io.send(.output(tail))
        try await Self.deliver(ownerDigest, to: mirror, io, handled)
        #expect(mirror.digestRepair.rule.checks == 1)
        #expect(io.resyncs.isEmpty)
    }

    /// A repair whose READY leaves the screen different gives up once, through the session's real restore path,
    /// even when that READY fails to restore; no later digest asks again.
    @Test func aRepairThatDoesNotConvergeGivesUpOnce() async throws {
        let (owner, ownerIO, _) = try await Self.session(Self.ownerBytes)
        defer { ownerIO.finish(); owner.close() }
        let (mirror, io, handled) = try await Self.session(Self.driftedBytes)
        defer { io.finish(); mirror.close() }
        let ownerDigest = try await Self.digest(of: owner)
        try await Self.deliver(ownerDigest, to: mirror, io, handled)
        #expect(io.resyncs == [.digestMismatch])

        // The repair's READY arrives (bytes that are no GHOSTSNP: it does not restore) and the screen stays drifted.
        #expect(await mirror.restoreSnapshot(Data([0, 1, 2, 3]), phase: .ready) == false)
        try await Self.deliver(ownerDigest, to: mirror, io, handled)
        #expect(mirror.digestRepair.rule.gaveUp)
        #expect(mirror.diagnosticFields(mirror.diagnostics)["digest_repair_gave_up"] as? Bool == true)
        try await Self.deliver(ownerDigest, to: mirror, io, handled, compared: false)
        #expect(mirror.digestRepair.rule.checks == 2)
        #expect(io.resyncs == [.digestMismatch])
        #expect(mirror.digestRepair.rule.repairs == 1)
    }

    @Test func aMatchingMirrorAsksForNothing() async throws {
        let (owner, ownerIO, _) = try await Self.session(Self.ownerBytes)
        defer { ownerIO.finish(); owner.close() }
        let (mirror, io, handled) = try await Self.session(Self.ownerBytes)
        defer { io.finish(); mirror.close() }
        try await Self.deliver(try await Self.digest(of: owner), to: mirror, io, handled)
        #expect(mirror.digestRepair.rule.checks == 1, "the digest was not compared")
        #expect(io.resyncs.isEmpty)
    }

    @Test func theSwitchOffIgnoresTheDigest() async throws {
        let (owner, ownerIO, _) = try await Self.session(Self.ownerBytes)
        defer { ownerIO.finish(); owner.close() }
        let (mirror, io, handled) = try await Self.session(Self.driftedBytes, repair: false)
        defer { io.finish(); mirror.close() }
        try await Self.deliver(try await Self.digest(of: owner), to: mirror, io, handled, compared: false)
        #expect(handled.value == 1, "the session never took up the digest")
        #expect(mirror.digestRepair.rule.checks == 0)
        #expect(mirror.digestRepair.rule.repairs == 0)
        #expect(io.resyncs.isEmpty)
    }

    @Test func theSwitchIsRegisteredAndOnByDefault() {
        let item = VariantSwitch.terminalDigestRepair
        #expect(item.name == "terminal.digestRepair")
        #expect(item.defaultVariant == "on")
        #expect(item.variants.map(\.value) == ["on", "off"])
        #expect(VariantSwitch.all.contains { $0.name == item.name })
        #expect(VariantSwitch.problems(in: VariantSwitch.all).isEmpty)
    }
}
