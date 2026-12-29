import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor
@Suite struct ThemedTextFieldCacheTests {
    @Test func textFieldAndSecureFieldSkipRedundantThemeColorPasses() {
        _ = NSApplication.shared
        let field = ThemedTextField(frame: .zero)
        var applies = 0
        field.onApplyThemeColors = { applies += 1 }

        field.placeholderString = "Search"
        #expect(applies == 1)

        // Repeat placeholder, appearance, and window notifications with identical resolved colors skip work.
        field.placeholderString = "Search"
        field.viewDidChangeEffectiveAppearance()
        field.applyThemeColors()
        #expect(applies == 1)

        // Updating placeholder invalidates once.
        field.placeholderString = "Filter"
        #expect(applies == 2)

        let secure = ThemedSecureTextField(frame: .zero)
        var secureApplies = 0
        secure.onApplyThemeColors = { secureApplies += 1 }
        secure.placeholderString = "Token"
        #expect(secureApplies == 1)
        secure.placeholderString = "Token"
        secure.applyThemeColors()
        #expect(secureApplies == 1)
    }
}
