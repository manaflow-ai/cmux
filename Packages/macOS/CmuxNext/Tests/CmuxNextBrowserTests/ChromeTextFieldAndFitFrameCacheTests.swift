import AppKit
@testable import CmuxNextBrowser
import Testing

@MainActor @Suite struct ChromeTextFieldAndFitFrameCacheTests {
    @Test func chromeTextFieldCachesPlaceholderAndUpdatesOnChange() throws {
        let field = ChromeTextField(frame: .zero)
        field.setPlaceholder("Search")
        let first = try #require(field.cachedPlaceholder)
        #expect(first.text == "Search")
        let firstAttr = field.placeholderAttributedString

        field.reapplyColors()
        let second = try #require(field.cachedPlaceholder)
        #expect(second.text == first.text)
        #expect(field.placeholderAttributedString === firstAttr)

        field.setPlaceholder("Enter URL")
        let updated = try #require(field.cachedPlaceholder)
        #expect(updated.text == "Enter URL")
        #expect(field.placeholderAttributedString?.string == "Enter URL")
    }

    @Test func chromeSecureTextFieldCachesPlaceholderAndUpdatesOnChange() throws {
        let field = ChromeSecureTextField(frame: .zero)
        field.setPlaceholder("Password")
        let first = try #require(field.cachedPlaceholder)
        #expect(first.text == "Password")

        field.setPlaceholder("Password")
        #expect(field.cachedPlaceholder?.text == "Password")

        field.setPlaceholder("Passphrase")
        #expect(field.cachedPlaceholder?.text == "Passphrase")
    }

    @Test func browserFitFrameViewCachesButtonStyleAcrossResizeUpdates() throws {
        let view = BrowserFitFrameView()
        let first = try #require(view.cachedButtonStyle)
        view.update(emulation: nil, presented: CGRect(x: 0, y: 0, width: 320, height: 640), layout: CGSize(width: 390, height: 844), scale: 0.75)
        let afterResize = try #require(view.cachedButtonStyle)
        #expect(afterResize.offTitle == first.offTitle)
        #expect(afterResize.font == first.font)
    }
}
