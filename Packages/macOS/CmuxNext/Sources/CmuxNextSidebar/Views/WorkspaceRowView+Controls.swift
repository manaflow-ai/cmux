import AppKit
import CmuxNextDesign
import CmuxNextIcons

// A workspace row's close, menu button, Unpin, tree fold and audio controls, each made the first time it shows
// (`RowControlSlot`, REOPEN-F7). Each maker reads the row's state for that control, so the row stays its one owner:
// the press calls the row's callback, the icon and label come from the row's model, the frame from its last layout.
extension WorkspaceRowView {
    /// Where the row's last layout put the menu button, made or not: the menu anchors there (`SidebarRowMenu`).
    var moreFrame: NSRect { moreSlot.frame }

    /// A control is lit: the pointer over it or pressing it, or the more button's menu open (`onControlsLit`).
    var controlsLit: Bool {
        if showsMenu { return true }
        let states = [closeSlot.made?.hover.state, moreSlot.made?.hover.state, pinSlot.made?.hover.state].compactMap { $0 }
        return states.contains { $0.hovering || $0.pressed }
    }

    func controlsLitChanged() { onControlsLit?(controlsLit) }

    func makeCloseButton() -> SidebarIconButton {
        let button = SidebarIconButton.rowClose(label: Strings.closeButton)
        button.onPress = { [weak self] in self?.onClose?() }
        button.hover.onStateChange = { [weak self] _ in self?.controlsLitChanged() }
        identify(button, as: "close")
        return button
    }

    func makeMoreButton() -> OverflowButton {
        let button = OverflowButton.rowControl(label: Strings.workspaceMenu)
        button.onPress = { [weak self] in self?.onMore?() }
        button.hover.onStateChange = { [weak self] _ in self?.controlsLitChanged() }
        button.showsMenu = showsMenu
        identify(button, as: "more")
        return button
    }

    func makePinButton() -> SidebarIconButton {
        let button = SidebarIconButton.rowControl(icon: .actionPin, label: Strings.pinWorkspace)
        button.onPress = { [weak self] in self?.onPin?() }
        button.hover.onStateChange = { [weak self] _ in self?.controlsLitChanged() }
        identify(button, as: "pin")
        return button
    }

    /// The hover pin says what a press does, never what the row is: Pin (an outline pin) on an unpinned row, Unpin
    /// (a struck-through pin) on a pinned one. The filled pin is only ever the pinned state (the Pinned section's rows
    /// and header), so a hover control never looks like the mark of a pinned row. Leo, 2026-11-21: "the pin button
    /// does not make sense. you expect this to be the pinned thing. but it isn't."
    func applyPin(_ button: SidebarIconButton, pinned: Bool) {
        button.icon = pinned ? .browserToolbarUnpin : .actionPin
        button.iconStyle = .line
        button.label = pinned ? Strings.unpinWorkspace : Strings.pinWorkspace
    }

    func makeTreeFoldButton() -> SidebarIconButton {
        let button = SidebarIconButton.rowControl(icon: .disclosureExpanded, label: Strings.collapseSessions)
        button.onPress = { [weak self] in self?.onToggleTree?() }
        applyTreeFold(button)
        return button
    }

    func makeAudioButton() -> SidebarIconButton {
        let button = SidebarIconButton.rowControl(icon: .browserTabAudio, label: Strings.muteTabs)
        button.onPress = { [weak self] in self?.onToggleAudio?() }
        applyAudio(button)
        return button
    }

    /// The speaker shows while the workspace's tabs play or are muted, crossed out while muted.
    func applyAudio(_ button: SidebarIconButton) {
        button.isHidden = audio == nil
        button.icon = audio == .muted ? .browserTabMuted : .browserTabAudio
        button.label = audio == .muted ? Strings.unmuteTabs : Strings.muteTabs
    }

    /// The chevron says what a press does: open a folded subtree or fold an open one.
    func applyTreeFold(_ button: SidebarIconButton) {
        button.icon = treeFold == .collapsed ? .disclosureCollapsed : .disclosureExpanded
        button.label = treeFold == .collapsed ? Strings.expandSessions : Strings.collapseSessions
    }

    /// The made controls' accessibility identifiers, for the row's workspace.
    func applyControlIdentifiers() {
        closeSlot.made.map { identify($0, as: "close") }
        moreSlot.made.map { identify($0, as: "more") }
        pinSlot.made.map { identify($0, as: "pin") }
    }

    private func identify(_ button: NSView, as control: String) {
        guard let id = lastConfiguration?.0.id else { return }
        button.setAccessibilityIdentifier("cmux.sidebar.workspace.\(id.rawValue).\(control)")
    }
}
