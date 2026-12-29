import AppKit
@testable import CmuxNextApps
import Testing

@MainActor @Suite struct AppFailureButtonCacheTests {
    @Test func appFailureViewCachesStyledButtonTitlesAcrossRepeatedAppearanceRefresh() throws {
        let view = AppFailureNSView()
        view.show(failure: AppFailureCopy(reason: "SyntaxError: Unexpected token"))
        let buttons = view.subviews.compactMap { $0 as? NSButton }
        #expect(buttons.count == 3)
        let firstAttrs = buttons.map(\.attributedTitle)
        #expect(view.cachedButtonTitles.count == 3)

        view.viewDidChangeEffectiveAppearance()
        for (button, firstAttr) in zip(buttons, firstAttrs) {
            #expect(button.attributedTitle === firstAttr)
        }
    }
}
