#if os(iOS)
@testable import CmuxTabsKit
import Testing
import UIKit

/// A dock still that came out one colour is never shown (fleet run dc5753fe: empty cards).
struct QuickSlidePreviewFlatTests {
    private func image(_ draw: (CGContext) -> Void) -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 40, height: 60)).image { draw($0.cgContext) }
    }

    @Test func aFlatStillIsFlat() {
        let black = image { $0.setFillColor(UIColor.black.cgColor); $0.fill(CGRect(x: 0, y: 0, width: 40, height: 60)) }
        let white = image { $0.setFillColor(UIColor.white.cgColor); $0.fill(CGRect(x: 0, y: 0, width: 40, height: 60)) }
        #expect(QuickSlidePreviewStore.isFlat(black))
        #expect(QuickSlidePreviewStore.isFlat(white))
    }

    @Test func aStillWithAPageIsNotFlat() {
        let page = image {
            $0.setFillColor(UIColor.black.cgColor); $0.fill(CGRect(x: 0, y: 0, width: 40, height: 60))
            $0.setFillColor(UIColor.white.cgColor); $0.fill(CGRect(x: 4, y: 10, width: 30, height: 12))
        }
        #expect(!QuickSlidePreviewStore.isFlat(page))
    }
}
#endif
