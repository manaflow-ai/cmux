#if canImport(Darwin)
import Foundation
import Testing
@testable import CmuxMobileNotifications

/// Every push banner and button read English on every phone: the module looked its words up with
/// `String(localized:)` but had no catalog, so the lookup fell through to the app's bundle, which has none
/// either. A German phone showed "Claude has a question", "Allow once" and "Deny". The words come from the
/// module's own catalog now; English is unchanged.
@MainActor @Suite struct PushTextLocalizedTests {
    static let keys = [
        "yourMac", "yourAgent", "newNotificationFrom", "hiddenPreviewsBody",
        "title.hasQuestion", "title.needsPermission", "title.finished", "title.stoppedWithError", "title.asks",
        "title.wantsToAct", "title.chiefReplied", "title.chief", "title.terminal", "title.terminalIn",
        "approval.asksToRunIn", "approval.asksToRun", "approval.request",
        "action.option", "action.answer", "action.allowOnce", "action.allowAlways", "action.deny", "action.reply",
        "action.replyTo", "action.retry", "action.send",
    ].map { "mobile.push.\($0)" }

    @Test func englishIsUnchanged() {
        #expect(PushBanner.fixedTitle(.question, agent: "Claude") == "Claude has a question")
        #expect(PushBanner.fixedTitle(.failed, agent: "Codex") == "Codex stopped with an error")
        #expect(ApprovalBanner.title(agent: "Claude", mac: "Studio") == "Claude wants to act on Studio")
        #expect(PushText.option(2) == "Option 2")
        #expect([PushText.allowOnce, PushText.allowAlways, PushText.deny] == ["Allow once", "Always allow", "Deny"])
        #expect(PushBanner.generic(macName: nil).body == "New notification from your Mac")
    }

    @Test func everyWordIsTranslated() throws {
        for language in ["de", "fr", "es", "ar", "ja", "ko", "zh-Hans", "zh-Hant"] {
            let path = try #require(PushText.catalogBundle.path(forResource: language, ofType: "lproj"), "no \(language).lproj")
            let table = try #require(Bundle(path: path))
            for key in Self.keys {
                let word = table.localizedString(forKey: key, value: "-", table: nil)
                #expect(word != "-" && word != key, "\(language) has no \(key)")
            }
        }
        let path = try #require(PushText.catalogBundle.path(forResource: "de", ofType: "lproj"))
        let german = try #require(Bundle(path: path))
        #expect(german.localizedString(forKey: "mobile.push.action.allowOnce", value: "-", table: nil) == "Einmal erlauben")
        let format = german.localizedString(forKey: "mobile.push.title.hasQuestion", value: "-", table: nil)
        #expect(String(format: format, "Claude") == "Claude hat eine Frage")
    }
}
#endif
