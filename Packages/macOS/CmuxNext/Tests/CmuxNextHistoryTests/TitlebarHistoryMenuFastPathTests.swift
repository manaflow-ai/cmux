import AppKit
@testable import CmuxNextHistory
import Testing

@MainActor
struct TitlebarHistoryMenuFastPathTests {
    @Test func fittingShortTitleFastPathMeasuresOnceAndLongTitleBinarySearches() {
        var shortCalls = 0
        let shortResult = TitlebarHistoryMenu.fitting(400) { length in
            shortCalls += 1
            return String("Short Tab".prefix(length))
        }
        #expect(shortResult == "Short Tab")
        #expect(shortCalls == 1)

        var longCalls = 0
        let fullLong = String(repeating: "W", count: TitlebarHistoryMenu.closedTitleLength)
        let narrowResult = TitlebarHistoryMenu.fitting(60) { length in
            longCalls += 1
            return String(fullLong.prefix(length))
        }
        #expect(narrowResult.count < TitlebarHistoryMenu.closedTitleLength)
        #expect(TitlebarHistoryMenu.titleWidth(narrowResult) <= 60)
        #expect(longCalls > 1)
    }

    @Test func closedRowsDeduplicateSymbolsAcrossRowsOfSameKind() throws {
        let rows = [
            TitlebarHistoryClosedRow(id: "1", kind: .browserTab, title: "Docs", detail: "example.com"),
            TitlebarHistoryClosedRow(id: "2", kind: .browserTab, title: "News", detail: "example.org"),
        ]
        let items = TitlebarHistoryMenu.closedRows(.rows(rows), icons: true, iconPointSize: 13, width: 260) { _, title in
            NSMenuItem(title: title, action: nil, keyEquivalent: "")
        }
        #expect(items.count == 2)
        let firstImage = try #require(items.first?.image)
        let secondImage = try #require(items.last?.image)
        #expect(firstImage === secondImage)
    }
}
