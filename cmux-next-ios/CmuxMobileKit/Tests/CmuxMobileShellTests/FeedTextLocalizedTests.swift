#if os(iOS)
import Foundation
import Testing
@testable import CmuxMobileFeed

/// The Feed had no catalog: its filters ("All", "Needs you", "Finished"), "Connecting to your Mac…", its
/// empty state, menus, cards and VoiceOver labels read English on every phone (2026-12-17, German phone).
/// Its words come from the module's own catalog now; English is unchanged, and the filters' raw values
/// stay the stored keys.
@MainActor @Suite struct FeedTextLocalizedTests {
    @Test func englishIsUnchanged() {
        #expect(FeedFilter.allCases.map(\.title) == ["All", "Needs you", "Finished", "Errors"])
        #expect(FeedFilter.allCases.map(\.rawValue) == ["All", "Needs you", "Finished", "Errors"])
        #expect(FeedText.connecting == "Connecting to your Mac…")
        #expect(FeedText.markAllRead == "Mark All Notifications as Read")
        #expect(FeedText.replyTo("Claude") == "Reply to Claude")
        #expect(FeedText.newCount(3) == "3 new")
        #expect(FeedText.showAllLines(12) == "Show all 12 lines")
        // A stack's fold line, missed by the first pass: "1 earlier update from Claude" stayed English.
        #expect(FeedFold(count: 1, expanded: false).title == "1 earlier update")
        #expect(FeedFold(count: 3, expanded: false).title == "3 earlier updates")
        #expect(FeedText.earlierUpdatesFrom("3 earlier updates", "Claude") == "3 earlier updates from Claude")
        // The question card's pager and the swipe actions, English literals until 2026-12-17.
        #expect(FeedText.pageOf(3, 3) == "3 of 3")
        #expect([FeedText.read, FeedText.allow] == ["Read", "Allow"])
        // VoiceOver's reading of a row's place, English literals until 2026-12-17.
        #expect(FeedText.inPlace("cmux") == "in cmux")
        #expect(FeedText.inPlaceAt("cmux", "Today at 2:05 PM") == "in cmux, Today at 2:05 PM")
    }

    @Test func germanReadsGerman() throws {
        let path = try #require(FeedText.catalogBundle.path(forResource: "de", ofType: "lproj"))
        let german = try #require(Bundle(path: path))
        func de(_ key: String) -> String { german.localizedString(forKey: "mobile.feed.\(key)", value: "-", table: nil) }
        #expect(de("filter.needsYou") == "Braucht dich")
        #expect(de("connecting") == "Verbindung zu deinem Mac wird hergestellt …")
        #expect(String.localizedStringWithFormat(de("showAllLines"), 12) == "Alle 12 Zeilen zeigen")
        #expect(String.localizedStringWithFormat(de("earlierUpdates"), 1) == "1 frühere Aktualisierung")
        #expect(String.localizedStringWithFormat(de("earlierUpdates"), 3) == "3 frühere Aktualisierungen")
        #expect(String(format: de("earlierUpdatesFrom"), "1 frühere Aktualisierung", "Claude") == "1 frühere Aktualisierung von Claude")
        #expect(String(format: de("question.pageOf"), 3, 3) == "3 von 3")
        #expect(de("swipe.read") == "Gelesen")
        #expect(de("swipe.allow") == "Erlauben")
        #expect(String(format: de("ax.inPlace"), "cmux") == "in cmux")
        #expect(String(format: de("ax.inPlaceAt"), "cmux", "Heute um 14:05") == "in cmux, Heute um 14:05")
    }

    @Test func everyKeyIsInEveryLanguage() throws {
        let keys = ["filter.all", "filter.needsYou", "filter.finished", "filter.errors", "connecting", "noEvents", "emptyBody",
                    "markAllRead", "clearAll", "openTab", "markUnread", "needsPermission", "chooseAny", "youReplied", "earlierUpdates", "earlierUpdatesFrom", "swipe.read", "swipe.allow", "question.pageOf", "ax.inPlace", "ax.inPlaceAt"]
        for language in ["de", "fr", "es", "ar", "ja", "ko", "zh-Hans", "zh-Hant"] {
            let path = try #require(FeedText.catalogBundle.path(forResource: language, ofType: "lproj"), "no \(language).lproj")
            let table = try #require(Bundle(path: path))
            for key in keys {
                let word = table.localizedString(forKey: "mobile.feed.\(key)", value: "-", table: nil)
                #expect(word != "-" && word != "mobile.feed.\(key)", "\(language) has no \(key)")
            }
        }
    }
}
#endif
