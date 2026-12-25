import AppKit
@testable import CmuxNextTerminal
import Testing

/// A multi-line paste with bracketed paste off asks nothing by default, as in cmux classic
/// (`confirmUnsafePaste` off by default); a user's own `clipboard-paste-protection` still wins.
@MainActor @Suite(.serialized) struct GhosttyPasteProtectionDefaultTests {
    @Test func cmuxTurnsPasteProtectionOffByDefault() throws {
        _ = NSApplication.shared
        #expect(try #require(GhosttyRuntime.pasteProtection(configText: "")) == false)
    }

    @Test func aUserSettingStillTurnsItOn() throws {
        _ = NSApplication.shared
        #expect(try #require(GhosttyRuntime.pasteProtection(configText: "clipboard-paste-protection = true\n")) == true)
    }

    @Test func theDefaultIsInTheLiveConfigLoad() throws {
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Sources/CmuxNextTerminal/GhosttyRuntime.swift"), encoding: .utf8)
        let load = try #require(source.range(of: "loadPasteProtectionDefault(into: config)"))
        let userFiles = try #require(source.range(of: "loadDefaultFiles(into: config)\n"))
        #expect(load.lowerBound < userFiles.lowerBound, "cmux's default loads before the user's files, so theirs win")
    }
}
