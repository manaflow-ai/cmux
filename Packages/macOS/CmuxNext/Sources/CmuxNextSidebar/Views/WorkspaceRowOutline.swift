import AppKit
import CmuxNextDesign

/// A workspace row's one border: the focus ring of the group the row stands for, as its header draws it, or, with
/// `sidebar.selectedWorkspaceOutline` set (opt-in, unset draws none), an outline in that color on the active row.
enum WorkspaceRowOutline {
    static func apply(to layer: CALayer?, keyboardFocused: Bool, selected: Bool,
                      outline: ThemeRGB? = DesignSettings.shared.sidebarSections.selectedWorkspaceOutline) {
        let color = keyboardFocused ? Palette.focusRing : selected ? outline?.nsColor : nil
        layer?.borderColor = (color ?? Palette.focusRing).cgColor
        layer?.borderWidth = color == nil ? 0 : Metrics.dividerThickness * 1.5
    }
}
