public import AppKit
public import CmuxNextDesign

extension RemoteLayerPaneView: KeyFamilyFollowing {
    /// The window gained or lost the keyboard (another window, another app): the helper draws active or inactive.
    public func keyFamilyChanged(inactive: Bool) { reportActivation() }
}

extension RemoteLayerPaneView: PanePointerFollowing {
    public func panePointerCursor(at point: NSPoint) -> NSCursor? { contextID == 0 ? nil : cursor }
    public func panePointerEntered(with event: NSEvent) { pointerEntered(event) }
    public func panePointerMoved(with event: NSEvent) { mouseMoved(with: event) }
    public func panePointerExited(with event: NSEvent) { mouseExited(with: event) }
}

extension RemoteLayerPaneView: ParkingObserver {
    /// A workspace above parked or came back without hiding: the helper hears the pane's visibility.
    public func parkingDidChange() { session?.reportVisibility() }
}
