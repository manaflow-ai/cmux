import AppKit
@testable import CmuxNextDesign
import CmuxNextDesignTokens
import CmuxNextDesignTestSupport
import Testing

/// Under floating panes (`Metrics.floatingPanes`), a loading or empty workspace whose `paneCardsInWindow`
/// is still empty must keep the main pane card unshaded rather than washing the whole content area in
/// `chromeFrameInk` until its panes finish their first layout.
@MainActor @Suite(.designSettingsHeld, .serialized) struct MainPaneChromeShadeEmptyCardsTests {
    private final class EmptyPaneCards: PaneCardSource {
        var paneCardsInWindow: [PaneCard] = []
        func observePaneCards(_ block: @escaping () -> Void) -> AnyObject { NSObject() }
    }

    @Test func emptyPaneCardsKeepMainCardUnshaded() throws {
        let design = DesignSettings.shared
        let before = (design.chromeStyle, design.titleAreaContrast, design.titleAreaTone)
        defer { (design.chromeStyle, design.titleAreaContrast, design.titleAreaTone) = before }
        design.chromeStyle = .shell
        design.titleAreaContrast = 1
        design.titleAreaTone = .subtleTone
        #expect(CornerFlush.current.isOn)

        let shade = MainPaneChromeShadeView(frame: CGRect(x: 0, y: 0, width: 600, height: 500))
        let card = CGRect(x: 100, y: 40, width: 400, height: 320)
        let cards = EmptyPaneCards()
        shade.paneCards = cards
        shade.update(card: card, radius: 12, alpha: 0.25)

        let layer = try #require(shade.layer?.sublayers?.first as? CAShapeLayer)
        let path = try #require(layer.path)
        // Center of the main pane card stays cut out (unshaded); the chrome margin outside it stays shaded.
        #expect(!path.contains(CGPoint(x: card.midX, y: card.midY), using: .evenOdd))
        #expect(path.contains(CGPoint(x: 20, y: 250), using: .evenOdd))
    }
}
