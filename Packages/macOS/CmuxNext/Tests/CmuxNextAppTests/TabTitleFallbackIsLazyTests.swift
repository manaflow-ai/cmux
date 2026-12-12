@testable import CmuxNextApp
@testable import CmuxNextDaemon
import CmuxNextTabs
import Foundation
import Testing

/// A TITLED TAB ASKS FOR NO FALLBACK NAME. `TabTitleResolver.title` worked out the untitled name of every tab it
/// named (the New Tab page check, the chat's title, the localized "Terminal") and then dropped it for each tab with
/// a title of its own. In a session of about 1,450 workspaces one 597 ms main-thread stall stood in that lookup,
/// under the sidebar's row pass. The fallback is now asked only for a tab that shows it, and its localized words
/// are looked up once per language (`TabTitleWords`).
@MainActor
struct TabTitleFallbackIsLazyTests {
    @MainActor final class Count { var looks = 0, pageChecks = 0 }

    private static func resolver(_ count: Count) -> TabTitleResolver {
        var titles = TabTitleResolver(newTabPages: [])
        titles.showsNewTabPage = { _ in count.pageChecks += 1; return false }
        titles.words = TabTitleWords(language: { .main }) { word in count.looks += 1; return "untitled-\(word)" }
        return titles
    }

    @Test func aTitledTabLooksUpNoFallbackName() {
        let count = Count(), titles = Self.resolver(count)
        let terminal = TabModel(TabSnapshot(surface: 1, kind: .pty, title: "Release build", url: ""))
        let page = TabModel(TabSnapshot(surface: 2, kind: .browser, title: "cmux docs", url: "https://cmux.com/docs"))
        for _ in 0..<50 {
            #expect(titles.title(terminal) == "Release build")
            #expect(titles.title(page) == "cmux docs")
        }
        #expect(count.looks == 0, "a titled tab looked up an untitled name \(count.looks) times in 100 title reads")
        #expect(count.pageChecks == 0, "a titled tab asked the New Tab pages \(count.pageChecks) times")
    }

    @Test func anUntitledTabLooksItsNameUpOncePerLanguage() {
        let count = Count(), titles = Self.resolver(count)
        let terminal = TabModel(TabSnapshot(surface: 3, kind: .pty, title: "", url: ""))
        for _ in 0..<50 { #expect(titles.title(terminal) == "untitled-terminal") }
        #expect(count.looks == 1, "50 reads of an untitled terminal's name looked it up \(count.looks) times")
    }
}
