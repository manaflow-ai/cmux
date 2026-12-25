public import AppKit
public import CmuxNextDesign

/// Size-before-unhide helper for `BrowserChromeView` so `viewDidUnhide` and `viewDidMoveToWindow`
/// observe exact target bounds and scale rather than stale parked geometry.
enum BrowserChromeReveal {
    static func resolvedScale(for chrome: BrowserChromeView) -> CGFloat {
        if let scale = chrome.window?.backingScaleFactor, scale > 0 { return scale }
        if let scale = chrome.explicitBackingScale, scale > 0 { return scale }
        return 2
    }

    static func prepare(_ chrome: BrowserChromeView, targetRect: CGRect, scale: CGFloat) {
        if scale > 0 { chrome.explicitBackingScale = scale }
        guard targetRect.width >= 1, targetRect.height >= 1 else { return }
        if chrome.frame != targetRect { chrome.frame = targetRect }
        chrome.needsLayout = true
        // Laid out only in its pane: nothing holds the height of a view with no superview, so its constraints solve to the
        // least they allow (the toolbar at y 0, the page area 0 high), and those frames stayed once it was in the pane.
        // The page gets the whole target until then: an earlier placement's page area is not this one's.
        var pageRect = CGRect(origin: .zero, size: targetRect.size)
        if chrome.superview != nil {
            chrome.layoutSubtreeIfNeeded()
            let area = chrome.contentContainer.bounds
            if area.width >= 1, area.height >= 1 { pageRect = area }
        }
        (chrome.tab.contentView as? any RevealPreparable)?.prepareForReveal(targetRect: pageRect, scale: resolvedScale(for: chrome))
    }
}

extension BrowserChromeView: RevealPreparable {
    var resolvedBackingScale: CGFloat { BrowserChromeReveal.resolvedScale(for: self) }
    public func prepareForReveal(targetRect: CGRect, scale: CGFloat) { BrowserChromeReveal.prepare(self, targetRect: targetRect, scale: scale) }
}
