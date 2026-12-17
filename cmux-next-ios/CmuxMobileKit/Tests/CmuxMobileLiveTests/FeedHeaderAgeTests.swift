#if os(iOS)
@testable import CmuxMobileFeed
import CmuxMobileMarkdown
import Foundation
import Testing
import UIKit

/// At accessibility text sizes a Feed row's header puts "place · 3m" on its own line. It was one label cut at
/// its tail, so a long place hid the row's age ("cmux.com ·…", ios-breaker-claude 2026-12-17): the place now
/// truncates and the age keeps its width, as it does on the one-line header at regular sizes.
@MainActor
@Suite struct FeedHeaderAgeTests {
    @Test func thePlaceGivesWayBeforeTheTime() {
        let long = FeedRowCell.sourceLine(width: 300, source: 400, time: 80)
        #expect(long.source == 216 && long.timeX == 220 && long.time == 80)
        let short = FeedRowCell.sourceLine(width: 300, source: 120, time: 80)
        #expect(short.source == 120 && short.timeX == 124 && short.time == 80)
        let noPlace = FeedRowCell.sourceLine(width: 300, source: 0, time: 80)
        #expect(noPlace.source == 0 && noPlace.timeX == 0 && noPlace.time == 80)
        let narrow = FeedRowCell.sourceLine(width: 60, source: 120, time: 80)
        #expect(narrow.source == 0 && narrow.time == 60)
    }

    @Test func theAgeStaysOnScreenAtTheLargestTextSize() {
        let category = UIContentSizeCategory.accessibilityExtraExtraExtraLarge
        let item = FeedItem(id: "age", kind: .response, workspaceID: "w", tabID: "t", agentName: "Codex", harness: "codex",
                            workspaceTitle: "cmux.com pricing page and checkout", markdown: "Fixed the pricing table.",
                            quote: nil, createdAt: Date().addingTimeInterval(-180))
        let key = FeedRowKey(item: item, state: FeedRowState(), width: 393, textSize: category.rawValue)
        let layout = FeedRowLayout.make(key, styles: NativeTextStyles(category: category), scale: 3)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: max(800, layout.height)))
        window.traitOverrides.preferredContentSizeCategory = category
        let cell = FeedRowCell(style: .default, reuseIdentifier: FeedRowCell.reuseID)
        cell.frame = CGRect(x: 0, y: 0, width: 393, height: layout.height)
        window.addSubview(cell)
        window.isHidden = false
        window.layoutIfNeeded()
        cell.apply(layout, item: nil)
        defer { window.isHidden = true }

        #expect(!cell.time.isHidden)
        #expect(cell.time.text == "· 3m")
        #expect(cell.time.frame.width >= ceil(cell.time.intrinsicContentSize.width), "the age is cut")
        #expect(cell.time.frame.maxX <= layout.header.maxX + 0.5, "the age runs off the header")
        #expect(cell.source.frame.width < ceil(cell.source.intrinsicContentSize.width), "this place is meant to be too long to fit")
        #expect(cell.source.frame.maxX <= cell.time.frame.minX, "the place runs under the age")
        #expect(cell.source.frame.minY == cell.time.frame.minY, "the place and the age share the second line")
    }
}
#endif
