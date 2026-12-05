import AppKit
import CmuxNextBrowser
import Foundation

/// Measure over design mode (CMUX-2253, ``BrowserMeasureScript``): the dock's ruler or M puts it on the
/// page; Escape gives the page back to design mode; ⌘C on a measured box is Copy for Agent, a card
/// that goes where design mode's picks go (Home's composer, else the workspace's agent chat), with
/// the box's crop.
extension BrowserDesignModeController {
    /// Handles `message` when it is Measure's or asks for Measure; false for design mode's own.
    func measure(_ message: Data, from page: any BrowserTab, key: String) -> Bool {
        if BrowserMeasureScript.isRequest(message) {
            startMeasure(on: page, key: key)
            return true
        }
        guard let said = BrowserMeasureScript.message(message, pageURL: page.state.url) else { return false }
        switch said {
        case .off:
            Task { [weak page] in await page?.stopMeasure() }
        case .copy(let card):
            deliver([card], from: page, key: key)
        case .snap:
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        case .guides(let guides):
            measureGuides.keep(guides, for: page.state.url)
        case .dock:
            break
        }
        return true
    }

    private func startMeasure(on page: any BrowserTab, key: String) {
        // Only over design mode; a second ask while it is on only tells the page again.
        guard cards[key] != nil else { return }
        let guides = measureGuides.guides(for: page.state.url)
        Task { [weak self, weak page] in
            do {
                try await page?.startMeasure(guides: guides)
            } catch {
                self?.notice(self?.strings.couldNotStart ?? "", key)
            }
        }
    }
}
