import AppKit
@testable import CmuxNextHome
import Testing

@MainActor @Suite struct HomeFirstRunAndOnboardingCacheTests {
    @Test func firstRunSwitchCardCachesButtonTitlesAcrossRepeatedApplyColors() throws {
        let card = HomeFirstRunSwitchCard(frame: NSRect(x: 0, y: 0, width: 320, height: 140))
        card.applyColors(primary: .labelColor, tertiary: .tertiaryLabelColor, fill: .windowBackgroundColor, border: .separatorColor)
        let firstHideAttr = card.hide.attributedTitle
        let firstSettingsAttr = card.openSettings.attributedTitle
        #expect(card.cachedHideTitleKey?.color == .tertiaryLabelColor)
        #expect(card.cachedSettingsTitleKey?.color == .labelColor)

        card.applyColors(primary: .labelColor, tertiary: .tertiaryLabelColor, fill: .windowBackgroundColor, border: .separatorColor)
        #expect(card.hide.attributedTitle === firstHideAttr)
        #expect(card.openSettings.attributedTitle === firstSettingsAttr)

        card.applyColors(primary: .secondaryLabelColor, tertiary: .tertiaryLabelColor, fill: .windowBackgroundColor, border: .separatorColor)
        #expect(card.hide.attributedTitle === firstHideAttr)
        #expect(card.cachedSettingsTitleKey?.color == .secondaryLabelColor)
    }

    @Test func onboardingCardCachesNameFieldPlaceholderAcrossRepeatedApplyColors() throws {
        let card = HomeChiefOnboardingCard(frame: NSRect(x: 0, y: 0, width: 420, height: 320))
        card.colors = HomeChiefOnboardingCard.Colors(
            ink: HomeChiefOnboardingInk.matching(.windowBackgroundColor),
            bubble: .windowBackgroundColor,
            bubbleText: .labelColor,
            accent: .controlAccentColor,
            onAccent: .white,
            danger: .systemRed,
            sent: [.controlAccentColor],
            sentStops: [0],
            sentText: .white
        )
        card.applyStoredColors()
        let firstKey = try #require(card.cachedPlaceholderKey)
        let firstPlaceholder = card.nameField.placeholderAttributedString

        card.applyStoredColors()
        #expect(card.cachedPlaceholderKey?.text == firstKey.text)
        #expect(card.nameField.placeholderAttributedString === firstPlaceholder)
    }
}
