import AppKit
import CmuxNextDesign

/// Leading pin click-to-unpin (`SidebarPinToggle`) on unified pinned `WorkspaceRowView` rows:
/// hovering directly over the filled leading pin crossfades it to the struck-through Unpin button,
/// and pressing it unpins the workspace (matching `SidebarItemRowView+PinToggle` and `GroupHeaderRowView+PinToggle`).
extension WorkspaceRowView {
    /// Lays out the interactive Unpin toggle over `leadingPin` when `shows` is true and the row's
    /// typestate allows direct workspace unpinning (`pinPresentation.leadingPinClickUnpinsWorkspace`).
    func layoutLeadingPinToggle(over pinFrame: CGRect, shows: Bool) {
        let offers = shows && pinPresentation.leadingPinClickUnpinsWorkspace && onPin != nil && !renaming
        if offers, leadingPinToggle == nil {
            let toggle = SidebarPinToggle(over: leadingPin, label: Strings.unpinWorkspace)
            toggle.markRestAlpha = (isArchived ? SidebarStyle.archivedAlpha : 1) * SidebarStyle.glyphOpacity
            toggle.onUnpin = { [weak self] in self?.onPin?() }
            addSubview(toggle.button)
            leadingPinToggle = toggle
        }
        leadingPinToggle?.markRestAlpha = (isArchived ? SidebarStyle.archivedAlpha : 1) * SidebarStyle.glyphOpacity
        if case let .workspace(id) = key {
            leadingPinToggle?.button.setAccessibilityIdentifier("cmux.sidebar.workspace.\(id.rawValue).leadingPin")
        }
        if !offers && exitingLeadingPin {
            leadingPinToggle?.button.isHidden = true
            return
        }
        leadingPinToggle?.place(over: pinFrame, enabled: offers)
    }
}
