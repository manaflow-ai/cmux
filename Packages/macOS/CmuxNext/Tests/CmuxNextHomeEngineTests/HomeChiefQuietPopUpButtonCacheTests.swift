import AppKit
@testable import CmuxNextHomeEngine
import Testing

/// ``HomeChiefQuietPopUpButton`` caches its measured title size across repeated Auto Layout passes
/// and invalidates when the selected item changes.
@MainActor @Suite struct HomeChiefQuietPopUpButtonCacheTests {
    @Test func cachesTitleSizeAcrossRepeatedIntrinsicContentSizeQueries() {
        let button = HomeChiefQuietPopUpButton(frame: .zero, pullsDown: false)
        button.addItems(withTitles: ["Daily", "Every hour"])
        button.selectItem(at: 0)

        var measured: [String] = []
        button.measureTitleSize = { text, _ in
            measured.append(text)
            return NSSize(width: CGFloat(text.count * 7), height: 14)
        }

        let first = button.intrinsicContentSize
        let second = button.intrinsicContentSize
        #expect(first == second)
        #expect(measured == ["Daily"])

        button.selectItem(at: 1)
        let third = button.intrinsicContentSize
        let fourth = button.intrinsicContentSize
        #expect(third == fourth)
        #expect(third.width > first.width)
        #expect(measured == ["Daily", "Every hour"])
    }
}
