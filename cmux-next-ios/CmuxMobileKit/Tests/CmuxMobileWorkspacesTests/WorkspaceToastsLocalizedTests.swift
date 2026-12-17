#if os(iOS)
import Foundation
import Testing
@testable import CmuxMobileWorkspaces

/// Every Workspaces toast was a String passed to `show(_:)` as it is, so a German or Arabic phone
/// read "Opened in a new tab.", "Connect to Studio first." and "Moved zsh to cmux." in English. They
/// come from the Workspaces catalog now (the lookup guard refuses a literal `show("…")`).
@MainActor @Suite struct WorkspaceToastsLocalizedTests {
    static let keys = [
        "anotherTabOpening", "connectFirst", "connectToOpen", "deleted", "forked", "forkedToNew",
        "homeTabsStay", "kindUnavailable", "linkNoNewTab", "moved", "movedToNew", "movedToWorkspace",
        "noSavedGroups", "openFromWorkspaces", "openedNewTab", "reopened", "splitsEqual", "stillOpening",
        "terminalChatClosed", "terminalChatIn", "undidLayout", "workspaceGone", "workspaceNotListed",
    ].map { "mobile.workspaces.toast.\($0)" }

    static func table(_ language: String) throws -> Bundle {
        let path = try #require(WorkspaceTabsSource.catalogBundle.path(forResource: language, ofType: "lproj"))
        return try #require(Bundle(path: path))
    }

    @Test func englishIsUnchanged() {
        #expect(WorkspaceTabsSource.stillOpening("zsh") == "Still opening zsh. Try again once it's open.")
    }

    @Test func everyToastHasItsOwnLineInEveryLanguage() throws {
        let english = try Self.table("en")
        for language in ["de", "fr", "es", "ar", "ja", "ko", "zh-Hans", "zh-Hant"] {
            let table = try Self.table(language)
            for key in Self.keys {
                let line = table.localizedString(forKey: key, value: "-", table: nil)
                #expect(line != "-" && line != key, "\(language) has no \(key)")
                #expect(line != english.localizedString(forKey: key, value: "-", table: nil), "\(language) \(key) is English")
            }
        }
    }

    @Test func germanToastsReadGerman() throws {
        let german = try Self.table("de")
        func de(_ key: String, _ args: CVarArg...) -> String {
            String(format: german.localizedString(forKey: "mobile.workspaces.toast.\(key)", value: "-", table: nil), arguments: args)
        }
        #expect(de("openedNewTab") == "In einem neuen Tab geöffnet.")
        #expect(de("moved", "zsh", "cmux") == "zsh nach cmux verschoben.")
        #expect(de("connectFirst", "Studio") == "Verbinde dich zuerst mit Studio.")
        #expect(de("kindUnavailable", "Browser", "Studio") == "Browser ist auf Studio gerade nicht verfügbar.")
    }
}
#endif
