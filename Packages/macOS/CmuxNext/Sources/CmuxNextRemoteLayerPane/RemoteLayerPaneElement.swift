@preconcurrency import AppKit // its elements predate Sendable; these are asked for and used on the main thread
import CmuxRemoteLayerWire

/// The element of a pane that answers a request AppKit declares free of the main actor (what is at a point, what has
/// the focus), on its way out of the main-actor code that picks it.
nonisolated enum RemoteLayerPaneElement: Sendable {
    /// The helper's own.
    case helper(RemoteLayerRemoteElement.Name)
    /// cmux's copy of one, or the pane.
    case copy(any NSAccessibilityProtocol)

    /// The element `pick` picks, for AppKit. It makes these requests on the main thread; one made anywhere else gets
    /// none.
    static func onMain(_ pick: @MainActor () -> Self?) -> Any? {
        guard Thread.isMainThread else { return nil }
        // main-proof: checked just above
        switch MainActor.assumeIsolated(pick) {
        case .helper(let name): return RemoteLayerRemoteElement(name)?.object
        case .copy(let element): return element
        case nil: return nil
        }
    }
}
