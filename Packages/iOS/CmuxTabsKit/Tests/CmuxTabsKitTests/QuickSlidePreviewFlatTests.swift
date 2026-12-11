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

    /// A terminal: one short line of thin text on a dark ground is not flat.
    @Test func aTerminalLineIsNotFlat() {
        let size = CGSize(width: 190, height: 400)
        let term = UIGraphicsImageRenderer(size: size).image {
            $0.cgContext.setFillColor(UIColor.black.cgColor); $0.cgContext.fill(CGRect(origin: .zero, size: size))
            ("zsh — cmux-next  $" as NSString).draw(at: CGPoint(x: 12, y: 70), withAttributes: [
                .font: UIFont.monospacedSystemFont(ofSize: 9, weight: .regular), .foregroundColor: UIColor.white])
        }
        #expect(!QuickSlidePreviewStore.isFlat(term))
    }

    /// A fresh shell on a real phone (Aziz, 2026-12-03): a two-glyph prompt at the page's top left,
    /// scaled into the card, on an empty dark page. It is a page, not a blank still.
    @Test func aFreshPromptIsNotFlat() {
        let size = CGSize(width: 185, height: 402)
        let term = UIGraphicsImageRenderer(size: size).image {
            $0.cgContext.setFillColor(UIColor(white: 0.11, alpha: 1).cgColor); $0.cgContext.fill(CGRect(origin: .zero, size: size))
            ("~ >" as NSString).draw(at: CGPoint(x: 3, y: 31), withAttributes: [
                .font: UIFont.monospacedSystemFont(ofSize: 5, weight: .regular), .foregroundColor: UIColor.systemGreen])
        }
        #expect(!QuickSlidePreviewStore.isFlat(term))
    }
}
#endif
