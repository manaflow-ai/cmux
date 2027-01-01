import AppKit
import CmuxNextDesign
@testable import CmuxNextHomeEngine
import Testing

@MainActor
@Suite struct HomeChiefSettingsControlsCacheTests {
    @Test func avatarButtonCachesMonogramAndThemeAcrossRepeatUpdatesAndInvalidatesOnAppearanceFlip() {
        _ = NSApplication.shared
        let button = HomeChiefAvatarButton(size: 40)
        button.appearance = NSAppearance(named: .aqua)

        var monogramRenders = 0
        button.renderMonogram = { _, side, _ in
            monogramRenders += 1
            return NSImage(size: NSSize(width: side, height: side))
        }
        var themeApplies = 0
        button.onApplyTheme = { themeApplies += 1 }

        // Initial monogram renders once and applies theme once.
        button.show(picture: nil, text: "AB")
        #expect(monogramRenders == 1)
        #expect(themeApplies == 1)

        // Repeat show with identical monogram & same appearance hits both caches.
        button.show(picture: nil, text: "AB")
        button.viewDidChangeEffectiveAppearance()
        #expect(monogramRenders == 1)
        #expect(themeApplies == 1)

        // Appearance flip invalidates both monogram light/dark cache and theme color cache.
        button.appearance = NSAppearance(named: .darkAqua)
        button.viewDidChangeEffectiveAppearance()
        #expect(monogramRenders == 2)
        #expect(themeApplies == 2)

        // Changing monogram text invalidates monogram cache.
        button.show(picture: nil, text: "CD")
        #expect(monogramRenders == 3)

        // Direct external contentTintColor mutation invalidates appliedThemeKey.
        button.contentTintColor = .systemRed
        button.viewDidChangeEffectiveAppearance()
        #expect(themeApplies == 3)
        #expect(button.contentTintColor != .systemRed)
    }

    @Test func linkButtonCachesAttributedTitleAndInvalidatesOnFontHoverAppearanceAndOverride() {
        _ = NSApplication.shared
        let button = HomeChiefLinkButton(title: "Show Traces", action: #selector(NSApplication.terminate(_:)))
        button.appearance = NSAppearance(named: .aqua)

        var titleBuilds = 0
        button.makeAttributedTitle = { text, font, color, hovered in
            titleBuilds += 1
            var attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
            if hovered { attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue }
            return NSAttributedString(string: text, attributes: attrs)
        }

        // First call after appearance set establishes cache at aqua.
        button.viewDidChangeEffectiveAppearance()
        let baselineBuilds = titleBuilds

        // Repeat unchanged writes & appearance notifications skip rebuilding.
        button.linkTitle = "Show Traces"
        button.ink = nil
        button.viewDidChangeEffectiveAppearance()
        #expect(titleBuilds == baselineBuilds)

        // Ink change rebuilds.
        button.ink = .secondary
        #expect(titleBuilds == baselineBuilds + 1)

        // Font change rebuilds.
        button.textFont = NSFont.systemFont(ofSize: 15, weight: .medium)
        #expect(titleBuilds == baselineBuilds + 2)

        // Appearance change invalidates color key and rebuilds.
        button.appearance = NSAppearance(named: .darkAqua)
        button.viewDidChangeEffectiveAppearance()
        #expect(titleBuilds == baselineBuilds + 3)

        // Direct attributedTitle mutation clears cache so next refresh restores styled title.
        button.attributedTitle = NSAttributedString(string: "Mutated")
        button.viewDidChangeEffectiveAppearance()
        #expect(titleBuilds == baselineBuilds + 4)
        #expect(button.attributedTitle.string == "Show Traces")
    }
}
