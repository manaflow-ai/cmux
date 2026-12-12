// test-category: guard why=each-read-of-the-history-sorted-every-entry-on-the-main-thread-field-hang-1613-ms
@testable import CmuxNextBrowser
import Foundation
import Testing

/// The New Tab page reads the whole history, newest first, each time one is made (`NewTabPage.omnibar`), and each
/// open native New Tab page reads it again whenever a favicon or a bookmark changes. Each read sorted every entry on
/// the main thread (a field hang trace: 1,613 ms in `InMemoryBrowserHistory.entries`).
///
/// The order is kept until the history changes: any number of reads after one write sort once, and the read after
/// each kind of write shows that write.
@MainActor
struct BrowserHistorySortedOnceTests {
    private static let pages = 200
    private static let reads = 50

    private static func url(_ path: String, host: String = "example.com") throws -> URL {
        try #require(URL(string: "https://\(host)/\(path)"))
    }

    private static func at(_ seconds: Double) -> Date { Date(timeIntervalSince1970: seconds) }

    /// `pages` pages of example.com: page `n` was visited at second `n`.
    private static func history() throws -> InMemoryBrowserHistory {
        let history = InMemoryBrowserHistory()
        for page in 0..<pages {
            history.recordVisit(url: try url("page-\(page)"), title: "page \(page)", at: at(Double(page)))
        }
        return history
    }

    @Test func readsAfterOneWriteSortOnce() throws {
        let history = try Self.history()
        let start = history.sorts
        let first = (0..<Self.reads).map { _ in history.entries }
        #expect(history.sorts - start == 1, "\(Self.reads) reads of an unchanged history sorted it \(history.sorts - start) times (want 1)")
        #expect(first[0].count == Self.pages)
        #expect(first[0].map(\.lastVisit) == first[0].map(\.lastVisit).sorted(by: >), "the kept order is not newest first")
        #expect(first.allSatisfy { $0 == first[0] })

        // One write: the next reads sort once more, and show it.
        let visited = try Self.url("page-7")
        history.recordVisit(url: visited, title: nil, at: Self.at(10_000))
        let second = (0..<Self.reads).map { _ in history.entries }
        #expect(history.sorts - start == 2, "\(Self.reads) reads after one visit sorted the history \(history.sorts - start - 1) times (want 1)")
        #expect(second[0].first?.url == visited)
        #expect(second.allSatisfy { $0 == second[0] })
    }

    /// Every write of the store drops the kept order. Each step reads before its write, so a write that kept the old
    /// order would show the old first entry.
    @Test func theReadAfterEachKindOfWriteShowsIt() throws {
        let history = try Self.history()
        let page = try Self.url("page-3"), imported = try Self.url("imported"), other = try Self.url("other", host: "other.test")
        func newest() -> BrowserHistoryEntry? { history.entries.first }
        #expect(newest()?.url.lastPathComponent == "page-\(Self.pages - 1)")

        history.recordVisit(url: page, title: nil, at: Self.at(1_000))
        #expect(newest()?.url == page, "a visit")

        history.updateTitle("renamed", for: page)
        #expect(newest()?.title == "renamed", "a title")

        history.merge([BrowserHistoryEntry(url: imported, title: "imported", visitCount: 1, lastVisit: Self.at(2_000))])
        #expect(newest()?.url == imported, "an import")

        history.removeEntry(for: imported)
        #expect(newest()?.url == page, "a removed page")

        history.forget(urls: [page])
        #expect(newest()?.url.lastPathComponent == "page-\(Self.pages - 1)", "forgotten pages")

        history.merge([BrowserHistoryEntry(url: other, title: nil, visitCount: 1, lastVisit: Self.at(3_000))])
        #expect(newest()?.url == other)
        history.forget(host: "other.test")
        #expect(newest()?.url.lastPathComponent == "page-\(Self.pages - 1)", "a forgotten site")

        // Pages 0 to 99 were visited before second 100; page 3 is gone.
        history.forget(since: Self.at(100))
        #expect(history.entries.count == 99, "history cleared since a time")
        #expect(newest()?.url.lastPathComponent == "page-99")

        history.forget(since: nil)
        #expect(history.entries.isEmpty, "history cleared")
    }
}
