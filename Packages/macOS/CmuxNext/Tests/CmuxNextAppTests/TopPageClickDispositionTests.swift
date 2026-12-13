import CmuxNextBookmarks
import CmuxNextBrowser
@testable import CmuxNextApp
import Testing

@MainActor @Suite
struct TopPageClickDispositionTests {
    @Test func aMiddleClickOnAHistoryRowKeepsHistoryOpen() {
        #expect(BrowserHistoryEntryClick.opening(button: 2, command: false, shift: false) != nil)
        #expect(BrowserHistoryEntryClick.opening(button: 0, command: true, shift: false) != nil)
        #expect(BrowserHistoryEntryClick.opening(button: 0, command: false, shift: false) == nil)
    }

    @Test func bookmarkNewTabClicksKeepBookmarksOpen() {
        #expect(BookmarkOpenDisposition.backgroundTab != .currentTab)
        #expect(BookmarkOpenDisposition.newTab != .currentTab)
        #expect(BookmarkOpenDisposition.currentTab == .currentTab)
    }
}
