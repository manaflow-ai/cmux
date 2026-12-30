import AppKit
@testable import CmuxNextTerminal
import Testing

@MainActor
@Suite struct TextBoxViewFastPathTests {
    @Test func textBoxViewCachesLineHeightAndBackgroundColor() {
        _ = NSApplication.shared
        let model = TextBoxModel()
        let view = TextBoxView(model: model)
        view.appearance = NSAppearance(named: .aqua)
        view.frame = NSRect(x: 0, y: 0, width: 400, height: 40)

        view.layout()
        let cachedHeight = view.cachedLineHeight
        #expect(cachedHeight != nil)
        #expect((cachedHeight?.height ?? 0) > 0)

        // Steady-state fittingSize and layout reuse cached line height.
        let size = view.fittingSize
        #expect(size.height > 0)
        view.layout()
        #expect(view.cachedLineHeight?.font == cachedHeight?.font)
        #expect(view.cachedLineHeight?.height == cachedHeight?.height)

        // updateLayer caches backgroundColor and refreshes on appearance switch.
        view.updateLayer()
        let aquaBg = view.appliedBackgroundColor
        #expect(aquaBg != nil)
        #expect(view.layer?.backgroundColor == aquaBg)

        view.updateLayer()
        #expect(view.appliedBackgroundColor == aquaBg)

        view.appearance = NSAppearance(named: .darkAqua)
        view.updateLayer()
        #expect(view.appliedBackgroundColor != nil)
        #expect(view.appliedBackgroundColor != aquaBg)
        #expect(view.layer?.backgroundColor == view.appliedBackgroundColor)
    }
}
