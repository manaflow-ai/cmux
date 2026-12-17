import Foundation
import Testing
@testable import CmuxMobileAgentChat

/// Every agent chat's tool rows ("Read", "Edited", "Ran"), their group summaries ("Read 3 files,
/// ran 2 commands") and the message menu's "Today, 3:03 PM" were English literals: a German phone
/// read them in English in every chat (2026-12-17). They come from the module's catalog now.
@Suite struct ToolWordingLocalizedTests {
    private static let keys = [
        "mobile.agentChat.tool.read", "mobile.agentChat.tool.edited", "mobile.agentChat.tool.ran",
        "mobile.agentChat.tool.readFailed", "mobile.agentChat.tool.searching", "mobile.agentChat.tool.thought",
        "mobile.agentChat.tool.summary.read", "mobile.agentChat.tool.summary.run", "mobile.agentChat.tool.summary.tool",
        "mobile.agentChat.menu.today", "mobile.agentChat.menu.yesterday",
    ]

    @Test func englishIsUnchanged() {
        let wording = ToolWording()
        func call(_ kind: ACPToolCall.Kind, _ status: ACPToolCall.Status = .completed, _ path: String = "a.swift") -> ACPToolCall {
            ACPToolCall(id: UUID().uuidString, title: "", kind: kind, status: status, locations: [.init(path: path)])
        }
        #expect(wording.verb(call(.read)).verb == "Read")
        #expect(wording.verb(call(.edit, .inProgress)).verb == "Editing")
        #expect(wording.verb(call(.edit, .failed)).verb == "Couldn't edit")
        #expect(wording.verb(call(.execute)).verb == "Ran")
        #expect(wording.summary([call(.read, .completed, "a"), call(.read, .completed, "b"), call(.execute)]) == "Read 2 files, ran a command")
        #expect(wording.summary([call(.read), call(.edit), call(.edit, .completed, "b")]) == "Read a file, edited 2 files")
        #expect(wording.summary([call(.search), call(.search, .completed, "b")]) == "Ran 2 searches")
        #expect(wording.summary([call(.search)]) == "Searched the code")
    }

    @Test func germanReadsGerman() throws {
        let german = try #require(ToolWording.catalogBundle.path(forResource: "de", ofType: "lproj").flatMap(Bundle.init(path:)))
        func word(_ key: String) -> String { german.localizedString(forKey: key, value: "-", table: nil) }
        #expect(word("mobile.agentChat.tool.read") == "Gelesen")
        #expect(word("mobile.agentChat.tool.ran") == "Ausgeführt")
        #expect(String.localizedStringWithFormat(word("mobile.agentChat.tool.summary.read"), 1) == "eine Datei gelesen")
        #expect(String.localizedStringWithFormat(word("mobile.agentChat.tool.summary.read"), 3) == "3 Dateien gelesen")
        #expect(String.localizedStringWithFormat(word("mobile.agentChat.tool.summary.run"), 2) == "2 Befehle ausgeführt")
        #expect(String(format: word("mobile.agentChat.menu.today"), "15:03") == "Heute, 15:03")
    }

    @Test func everyKeyIsInEveryLanguage() throws {
        let english = try #require(ToolWording.catalogBundle.path(forResource: "en", ofType: "lproj").flatMap(Bundle.init(path:)))
        for language in ["de", "fr", "es", "ar", "ja", "ko", "zh-Hans", "zh-Hant"] {
            let table = try #require(ToolWording.catalogBundle.path(forResource: language, ofType: "lproj").flatMap(Bundle.init(path:)), "no \(language).lproj")
            for key in Self.keys {
                let word = table.localizedString(forKey: key, value: "-", table: nil)
                let base = english.localizedString(forKey: key, value: "-", table: nil)
                #expect(word != "-" && word != key, "\(language) has no \(key)")
                // A plural entry's raw value is its format ("%#@value@") in every language: compare the text it
                // formats with a count. Only plural keys take one: "%@" given an Int reads it as an object (crash).
                if key.contains(".summary.") {
                    #expect(String.localizedStringWithFormat(word, 3) != String.localizedStringWithFormat(base, 3), "\(language) \(key) is still English")
                } else {
                    #expect(word != base, "\(language) \(key) is still English")
                }
            }
        }
    }
}
