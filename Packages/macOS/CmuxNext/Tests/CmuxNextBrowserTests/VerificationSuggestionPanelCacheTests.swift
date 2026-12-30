import AppKit
@testable import CmuxNextBrowser
import CmuxNextBrowserCore
import CmuxNextDesign
import CmuxNextTestSupport
import Foundation
import Testing

@MainActor @Suite(.serialized, .closesItsWindows) struct VerificationSuggestionPanelCacheTests {
    @Test func cachesCardSizeAndInvalidatesOnSelectionAndUserScaleChanges() {
        _ = NSApplication.shared
        let offer = VerificationOffer(
            emailID: "email-1",
            tab: BrowserTabID(rawValue: "tab-1"),
            senderSite: "slack.com",
            pageOrigin: "https://slack.com",
            code: "482913",
            link: nil,
            expiresAt: Date().addingTimeInterval(300)
        )
        let prompt = BrowserPrompt(kind: .verificationOffer(offer), origin: "https://slack.com") { _ in }
        let panel = VerificationSuggestionPanel(prompt: prompt, offer: offer)
        defer { panel.close() }

        let first = panel.cardSize
        #expect(first.width >= 200)
        #expect(first.height > 0)
        #expect(panel.sizeMeasureCount == 1)

        // Repeated cardSize reads hit cache without re-running row.fittingSize.
        #expect(panel.cardSize == first)
        #expect(panel.cardSize == first)
        #expect(panel.sizeMeasureCount == 1)

        // Selection toggles keyHint visibility and invalidates the cached size.
        panel.isSelected = true
        _ = panel.cardSize
        #expect(panel.sizeMeasureCount == 2)
        _ = panel.cardSize
        #expect(panel.sizeMeasureCount == 2)

        // Chrome font scale override invalidates Typography.userScale and re-measures.
        let design = DesignSettings.shared
        let previous = design.overrides[.chromeFontSize]
        defer { design.setOverride(.chromeFontSize, previous) }
        design.setOverride(.chromeFontSize, (previous ?? Metrics.tokens.bodySize) + 2)
        _ = panel.cardSize
        #expect(panel.sizeMeasureCount == 3)
    }
}
