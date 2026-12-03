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

    /// A mirror session over a scripted IO, at a locked 40x6 grid, after `bytes` were parsed.
    private static func session(_ bytes: Data, repair: Bool = true) async throws -> (TerminalSession, ScriptedTerminalIO) {
        _ = NSApplication.shared
        _ = GhosttyRuntime.shared
        let io = ScriptedTerminalIO()
        let session = TerminalSession(io: io, ownsGeometry: false)
        session.digestRepair.enabled = { repair }
        try #require(session.surfaceView.surface != nil, "libghostty created no surface")
        io.send(.resize(cols: 40, rows: 6))
        io.send(.output(bytes))
        try await settle(session)
        return (session, io)
    }

    /// Lets the session take what was sent and the lane parse it.
    private static func settle(_ session: TerminalSession) async throws {
        try await Task.sleep(for: .milliseconds(150)) // test: the session's event loop takes the queued events
        await session.surfaceView.lane?.drained()
        try await Task.sleep(for: .milliseconds(150)) // test: the writer task hands a request to the IO
    }

    private static func digest(of session: TerminalSession) async throws -> TerminalScreenDigestScreen {
        let lane = try #require(session.surfaceView.lane)
        return try #require(await lane.read { TerminalDigestRepair.readScreenDigest($0, capacity: 64) })
    }

    @Test func aDriftedMirrorAsksForOneDigestMismatchSnapshot() async throws {
        let (owner, ownerIO) = try await Self.session(Self.ownerBytes)
        defer { ownerIO.finish(); owner.close() }
        let (mirror, io) = try await Self.session(Self.driftedBytes)
        defer { io.finish(); mirror.close() }
        let ownerDigest = try await Self.digest(of: owner)
        #expect(ownerDigest.rows == 6 && ownerDigest.columns == 40)
        // The two real surfaces differ in exactly row 0.
        let mirrorDigest = try await Self.digest(of: mirror)
        #expect(TerminalScreenDigestCheck.compare(mac: mirrorDigest, daemon: ownerDigest)?.rows == [0])

        io.send(.screenDigest(ownerDigest))
        try await Self.settle(mirror)
        #expect(io.resyncs == [.digestMismatch])
        #expect(mirror.digestRepair.rule.repairs == 1)
        #expect(mirror.diagnosticFields(mirror.diagnostics)["digest_repairs"] as? Int == 1)

        // The next idle digest within 5 s asks for nothing more.
        io.send(.screenDigest(ownerDigest))
        try await Self.settle(mirror)
        #expect(io.resyncs == [.digestMismatch])
    }

    @Test func aMatchingMirrorAsksForNothing() async throws {
        let (owner, ownerIO) = try await Self.session(Self.ownerBytes)
        defer { ownerIO.finish(); owner.close() }
        let (mirror, io) = try await Self.session(Self.ownerBytes)
        defer { io.finish(); mirror.close() }
        io.send(.screenDigest(try await Self.digest(of: owner)))
        try await Self.settle(mirror)
        #expect(io.resyncs.isEmpty)
        #expect(mirror.digestRepair.rule.checks == 1, "the digest was not compared")
    }

    @Test func theSwitchOffIgnoresTheDigest() async throws {
        let (owner, ownerIO) = try await Self.session(Self.ownerBytes)
        defer { ownerIO.finish(); owner.close() }
        let (mirror, io) = try await Self.session(Self.driftedBytes, repair: false)
        defer { io.finish(); mirror.close() }
        io.send(.screenDigest(try await Self.digest(of: owner)))
        try await Self.settle(mirror)
        #expect(io.resyncs.isEmpty)
        #expect(mirror.digestRepair.rule.checks == 0)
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
