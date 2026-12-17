import AppKit
import CmuxNextDesign
import CmuxNextHistory

// The top row's controls as tests and strips see them: the static sidebar
// toggle and history buttons in the toolbar band (R68, R69), the traffic
// lights, and the badge after them.
extension WindowRootView {
    /// The toggle's frame in window coordinates.
    var sidebarToggleFrame: CGRect? {
        let toggle = toolbarBand.sidebarToggle
        return toggle.convert(toggle.bounds, to: nil)
    }
    /// A history button's frame in window coordinates (R69).
    func historyButtonFrame(_ direction: LocationTrailDirection) -> CGRect? {
        let button = toolbarBand.historyButton(direction)
        return button.convert(button.bounds, to: nil)
    }

    /// The badge's frame in window coordinates while it shows.
    var titlebarBadgeFrame: CGRect? {
        titlebarBadge.flatMap { $0.isHidden ? nil : $0.convert($0.bounds, to: nil) }
    }

    /// What strips under the top row keep clear (window coordinates): the
    /// toolbar band over a left sidebar (a right one's is at the window's right edge) and, while they
    /// show, the badge, the host pressure indicator and the live mode badge (sidebar hidden) after it.
    var titlebarAccessoryFrame: CGRect {
        let band = sidebarSide == .left ? toolbarBand.convert(toolbarBand.bounds, to: nil) : nil
        let shown = [band, titlebarBadgeFrame] + [hostPressureIndicator, extensionStatusStrip, liveModeBadge].map { $0.flatMap { $0.isHidden ? nil : $0.convert($0.bounds, to: nil) } }
        return shown.compactMap(\.self).reduce(nil as CGRect?) { $0?.union($1) ?? $1 } ?? .zero
    }

    /// As ``titlebarAccessoryFrame`` with the band at its fully open width (its hover reveal never
    /// moves what keeps clear of this).
    var titlebarAccessoryReserve: CGRect {
        let frame = titlebarAccessoryFrame
        return sidebarSide == .left ? toolbarBandReserve.map { frame.union($0) } ?? frame : frame
    }

    /// After the band over a left sidebar (after the lights over a right one), the badge while
    /// `showsTitlebarBadge`, then the host pressure indicator while it shows, `space2` apart, centered on `midY`.
    func layoutTitlebarAccessories(midY: CGFloat, lightsMaxX: CGFloat) {
        titlebarBadge?.isHidden = !showsTitlebarBadge || presentsPage
        let after = sidebarSide == .left ? toolbarBand.frame : CGRect(x: lightsMaxX, y: midY, width: 0, height: 0)
        WindowTitlebar.layoutAccessories(after: after, badge: showsTitlebarBadge ? titlebarBadge : nil,
                                        indicator: hostPressureIndicator,
                                        indicatorWidth: (hostPressureIndicator as? HostPressureIndicatorView)?.width ?? TitlebarBandButton.side,
                                        centeredOn: midY, scale: window?.backingScaleFactor ?? 1, extensionStatus: extensionStatusStrip,
                                        extensionStatusWidth: extensionStatusStrip?.width ?? 0, trailing: liveModeBadge, showsTrailing: sidebarHidden)
    }
}
