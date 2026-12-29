import AppKit
@testable import CmuxNextActions
import Testing

@MainActor
struct MenuProfileCardViewCacheTests {
    @Test func skipsRedundantLayoutPartsUntilBoundsChange() {
        let view = MenuProfileCardView(title: "Leo", subtitle: "leo@example.com", image: nil)
        #expect(view.layoutApplyCount == 1)

        view.layout()
        #expect(view.layoutApplyCount == 1)

        view.layout()
        #expect(view.layoutApplyCount == 1)

        view.frame = NSRect(x: 0, y: 0, width: 320, height: view.frame.height)
        view.layout()
        #expect(view.layoutApplyCount == 2)

        view.layout()
        #expect(view.layoutApplyCount == 2)
    }
}
