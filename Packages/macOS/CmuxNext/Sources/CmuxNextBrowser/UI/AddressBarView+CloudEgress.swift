public import AppKit

// The Cloud browser's egress switch (https://github.com/manaflow-ai/cmux/issues/76303), right before Annotate Page.
extension AddressBarView {
    /// Shows the egress switch for the page on screen; nil hides it (a tab that is not a Cloud browser's).
    public func setEgressSwitch(_ state: BrowserEgressSwitch?) {
        guard state != egressButton.shown else { return }
        egressButton.show(state)
        updateStarVisibility()
    }

    /// What the egress switch shows now; nil while it is hidden (tests, diagnostics).
    public var egressSwitch: BrowserEgressSwitch? { egressButton.shown }

    /// A choice made with the switch: a click's toggle or a row of its menu.
    public var onEgressChoice: ((BrowserEgressSwitch.Choice) -> Void)? {
        get { egressButton.onChoose }
        set { egressButton.onChoose = newValue }
    }

    /// The switch's menu: the App's `browser.cloudEgress` rows (`BrowserEgressSwitch.menuTitle(_:)`).
    public var egressMenu: (() -> NSMenu?)? {
        get { egressButton.makeChoicesMenu }
        set { egressButton.makeChoicesMenu = newValue }
    }
}
