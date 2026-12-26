@testable import CmuxNextTerminal
import Foundation
import Testing

struct GhosttyConfigFontFamilyTests {
    @Test func allFontFamiliesFollowGhosttyOrderAndReset() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "font-family-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let base = directory.appending(path: "config")
        let include = directory.appending(path: "include")
        try "font-family = \"Iosevka\"\nfont-family = \"Menlo\"\n".write(to: base, atomically: true, encoding: .utf8)
        try "# the include wins\nfont-family = \"\"\nfont-family = \"Noto Sans Mono CJK JP\"\n".write(to: include, atomically: true, encoding: .utf8)

        #expect(GhosttyConfigFontFamily.families(inFiles: [base.path, include.path]) == ["Noto Sans Mono CJK JP"])
        #expect(GhosttyConfigFontFamily.family(inFiles: [base.path, include.path]) == "Noto Sans Mono CJK JP")
    }

    @Test func unrelatedLinesAndCommentsDoNotBecomeFontFamilies() {
        let text = """
        font-size = 13
        # font-family = \"Comment\"
        font-family = Iosevka
        other-font-family = \"Nope\"
        """
        #expect(GhosttyConfigFontFamily.fontFamilies(configText: text) == ["Iosevka"])
    }

    @Test func quotedFamilyNamesDecodeGhosttyEscapes() {
        let text = #"font-family = "Quote \"Mono\" \\ Wide""#
        #expect(GhosttyConfigFontFamily.fontFamilies(configText: text) == ["Quote \"Mono\" \\ Wide"])
    }

    @Test func summaryTracksCodepointMapSetResetAndCommentsAcrossFiles() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "font-summary-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let base = directory.appending(path: "config")
        let reset = directory.appending(path: "reset")
        let remap = directory.appending(path: "remap")
        try """
        font-family = Menlo
        # font-codepoint-map = U+4E00-U+9FFF=PingFang SC
        clipboard-codepoint-map = U+4E00-U+9FFF=PingFang SC
        font-codepoint-map = U+4E00-U+9FFF=PingFang SC
        """.write(to: base, atomically: true, encoding: .utf8)
        try "font-codepoint-map = \"\"\n".write(to: reset, atomically: true, encoding: .utf8)
        try "font-codepoint-map = U+3000-U+303F=Hiragino Sans\n".write(to: remap, atomically: true, encoding: .utf8)

        let afterBase = GhosttyConfigFontFamily.summary(inFiles: [base.path])
        #expect(afterBase == .init(families: ["Menlo"], hasCodepointMap: true))

        let afterReset = GhosttyConfigFontFamily.summary(inFiles: [base.path, reset.path])
        #expect(afterReset == .init(families: ["Menlo"], hasCodepointMap: false))

        let afterRemap = GhosttyConfigFontFamily.summary(inFiles: [base.path, reset.path, remap.path])
        #expect(afterRemap == .init(families: ["Menlo"], hasCodepointMap: true))
    }
}
