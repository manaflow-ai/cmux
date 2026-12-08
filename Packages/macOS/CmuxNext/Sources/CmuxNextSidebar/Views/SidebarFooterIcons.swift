import AppKit
import CmuxNextDesign

/// `sidebar.footerIcons` (off by default; a look turns it on, customize-app-profiles' t3-code foot row): Settings,
/// Source Control and Usage buttons on the footer line, right to left before the Search button. A press runs the
/// button's registry action through ``onAction`` (the App wires it), so each does what its menu item and shortcut do.
@MainActor
public final class SidebarFooterIcons {
    /// The registry actions the buttons run, leading to trailing.
    public static let actions = ["openSettings", "openDiffViewer", "chief.openUsage"]
    /// A press: the action id to perform.
    public var onAction: ((String) -> Void)?
    let buttons: [SidebarIconButton] = [
        SidebarIconButton(symbol: "gearshape", pointSize: { Metrics.iconSize }, label: SectionStrings.settings),
        SidebarIconButton(symbol: "arrow.triangle.branch", pointSize: { Metrics.iconSize }, label: Strings.footerSourceControl),
        SidebarIconButton(symbol: "chart.bar", pointSize: { Metrics.iconSize }, label: Strings.footerUsage),
    ]

    init() {}

    func install(in host: NSView) {
        for (button, action) in zip(buttons, Self.actions) {
            button.setAccessibilityIdentifier("cmux.sidebar.footer." + action)
            button.onPress = { [weak self] in self?.onAction?(action) }
            button.isHidden = true
            host.addSubview(button)
        }
    }

    /// Lays the buttons out right to left, ending `space1` before `end` (Search's minX, or the footer's trailing
    /// inset), centered on `midY`; never past `start` (where the leading items end). Returns the leftmost
    /// button's minX, or `end` unchanged while they are off or do not all fit (then none shows).
    func place(shown: Bool, start: CGFloat, end: CGFloat, midY: CGFloat, side: CGFloat, scale: CGFloat) -> CGFloat {
        let width = CGFloat(buttons.count) * side + CGFloat(buttons.count - 1) * Metrics.space1
        guard shown, end - Metrics.space1 - width >= start else {
            for button in buttons { button.isHidden = true }
            return end
        }
        var x = end - Metrics.space1 - width
        let y = ((midY - side / 2) * scale).rounded(.down) / scale
        for button in buttons {
            button.isHidden = false
            button.frame = NSRect(x: (x * scale).rounded() / scale, y: y, width: side, height: side)
            x += side + Metrics.space1
        }
        return buttons[0].frame.minX
    }
}

extension SidebarFooterBand {
    /// Places ``SidebarView/footerIcons`` before `searchMinX` and returns where the footer's trailing controls now
    /// start: the icons' minX, or `searchMinX` while they do not show.
    func placeFooterIcons(before searchMinX: CGFloat?) -> CGFloat? {
        guard let host else { return searchMinX }
        let sections = host.design.sidebarSections
        let side = searchSide
        let footer = host.footer.frame
        let midY = bandFirstRow?.frame.midY ?? (footer.height > 0 ? footer.midY : host.bounds.maxY - SidebarStyle.bottomInset - side / 2)
        let end = searchMinX ?? host.bounds.width - Metrics.space4 + Metrics.space1
        let minX = host.footerIcons.place(shown: sections.footerIcons && !sections.noFade, start: (bandFirstRow?.itemsMaxX ?? 0) + Metrics.space2,
                                          end: end, midY: midY, side: side, scale: host.window?.backingScaleFactor ?? 2)
        return minX == end ? searchMinX : minX
    }
}
