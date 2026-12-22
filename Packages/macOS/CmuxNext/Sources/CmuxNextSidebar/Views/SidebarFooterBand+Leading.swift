import AppKit
import CmuxNextDesign

/// The footer line's buttons right after the profile avatar: Cloud v1, then Live.
extension SidebarFooterBand {
    // MARK: Cloud v1

    /// Places the Cloud v1 button (``SidebarCloudButton``) right after the profile avatar, `space2` from it, centered on
    /// the avatar's line; at the footer's leading inset when the band shows no items. Returns its maxX in the sidebar's
    /// coordinates, nil while it does not show (no paid Classic account, `sidebar.noFade`, or no room).
    func placeCloudV1(before searchMinX: CGFloat?) -> CGFloat? {
        guard let host else { return nil }
        let shows = host.cloudV1.isAvailable && !host.design.sidebarSections.noFade
        host.cloudV1.button.isHidden = !shows
        return shows ? placeLeading(host.cloudV1.button, before: searchMinX, after: nil) : nil
    }

    // MARK: Live toggle

    /// Places the Live toggle (`host.liveButton`) on the footer line right after the profile avatar, `space2` from it,
    /// centered on the avatar's line; at the footer's leading inset when the band shows no items (Leo 2026-11-24: "the
    /// bottom left of the sidebar area ... right after the profile avatar"). It never reaches `searchMinX`: with no
    /// room it steps out of the line (zero frame). Returns its maxX in the sidebar's coordinates, nil while it does
    /// not show (`sidebar.showLiveToggle` off, `sidebar.noFade`, or no room).
    @discardableResult
    func placeLiveToggle(before searchMinX: CGFloat?, after cloudMaxX: CGFloat? = nil) -> CGFloat? {
        guard let host else { return nil }
        let button = host.liveButton
        guard host.design.sidebarSections.showLiveToggle, !host.design.sidebarSections.noFade else {
            button.isHidden = true
            return nil
        }
        button.isHidden = false
        return placeLeading(button, before: searchMinX, after: cloudMaxX)
    }

    /// Puts `button` `space2` after `maxX` (else after the avatar, else at the footer's leading inset). With no room before
    /// `searchMinX` it steps out of the line (zero frame) and this returns nil.
    private func placeLeading(_ button: NSView, before searchMinX: CGFloat?, after maxX: CGFloat?) -> CGFloat? {
        guard let host else { return nil }
        let side = searchSide, footer = host.footer.frame, row = bandFirstRow
        let x = (maxX ?? row?.itemsMaxX).map { $0 + Metrics.space2 } ?? Metrics.space4
        let midY = row?.frame.midY ?? (footer.height > 0 ? footer.midY : host.bounds.maxY - SidebarStyle.bottomInset - side / 2)
        let end = (searchMinX ?? host.bounds.width - Metrics.space4) - Metrics.space1
        guard x + side <= end else {
            button.frame = .zero
            return nil
        }
        let scale = host.window?.backingScaleFactor ?? 2
        button.frame = NSRect(x: (x * scale).rounded() / scale, y: ((midY - side / 2) * scale).rounded() / scale,
                              width: side, height: side)
        return button.frame.maxX
    }
}
