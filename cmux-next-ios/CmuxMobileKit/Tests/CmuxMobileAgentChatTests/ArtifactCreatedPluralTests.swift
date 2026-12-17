#if canImport(Darwin)
import Foundation
import Testing
@testable import CmuxMobileAgentChat

/// A file an agent created with one line read "Created · 1 lines": the label was a format String, so every
/// count took the English plural, and Arabic read "سطر" for every count. It is a plural catalog entry now.
@MainActor @Suite struct ArtifactCreatedPluralTests {
    @Test func englishSaysOneLineInTheSingular() {
        #expect(SessionArtifacts.createdLabel(lines: 1) == "Created · 1 line")
        #expect(SessionArtifacts.createdLabel(lines: 12) == "Created · 12 lines")
    }

    @Test func germanUsesItsOwnPluralForms() throws {
        func format(_ language: String, _ count: Int) throws -> String {
            let path = try #require(ChatSpokenCounts.catalogBundle.path(forResource: language, ofType: "lproj"))
            let table = try #require(Bundle(path: path))
            let format = table.localizedString(forKey: "mobile.agentChat.artifacts.created", value: "-", table: nil)
            return String.localizedStringWithFormat(format, count)
        }
        #expect(try format("de", 1) == "Erstellt · 1 Zeile")
        #expect(try format("de", 3) == "Erstellt · 3 Zeilen")
    }
}
#endif
