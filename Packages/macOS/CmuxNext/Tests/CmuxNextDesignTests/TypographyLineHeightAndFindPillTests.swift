import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor @Suite struct TypographyLineHeightAndFindPillTests {
    @Test func sharedDefaultLineHeightMatchesFreshLayoutManagerAcrossFonts() {
        let fonts: [NSFont] = [
            .systemFont(ofSize: 11),
            .systemFont(ofSize: 13, weight: .medium),
            .monospacedSystemFont(ofSize: 12, weight: .regular),
            .systemFont(ofSize: 18, weight: .semibold),
        ]
        let reference = NSLayoutManager()
        for font in fonts {
            #expect(Typography.defaultLineHeight(for: font) == reference.defaultLineHeight(for: font))
        }
    }

    @Test func findPillButtonCachesAttributedTitleAcrossUnchangedAppliesAndUpdatesOnStateChange() throws {
        let button = FindPillButton(image: nil, title: "Aa", toggle: true, target: nil, action: #selector(NSObject.description))
        button.applyColors()
        let first = try #require(button.cachedAttributedTitle)
        #expect(first.title == "Aa")

        button.applyColors()
        let second = try #require(button.cachedAttributedTitle)
        #expect(first.attributed === second.attributed)

        button.state = .on
        let toggled = try #require(button.cachedAttributedTitle)
        #expect(toggled.attributed !== first.attributed)
    }
}
