public import AppKit
import CmuxNextCompat

extension ChiefPanelView {
    /// Keep a separate transcript mounted while Home and the right Dock are both visible.
    /// The preferred conversation may arrive after the Dock opens, or change while it is open.
    public func followDockChief(_ source: @escaping @MainActor @Sendable () -> String?, unavailable: String,
                                make: @escaping @MainActor (String) -> NSView) -> NSView? {
        guard dockChiefTask == nil else { return nil }
        let (first, later) = ObservationStream.current { source() }
        func content(_ id: String?) -> NSView {
            if let id { return make(id) }
            let label = NSTextField(wrappingLabelWithString: unavailable)
            label.alignment = .center
            return label
        }
        // task-owner: the Dock pane, cancelled when it unmounts or switches to a standalone panel.
        dockChiefTask = Task { [weak self] in
            for await id in later {
                guard let self, !Task.isCancelled else { return }
                _ = self.hold(content(id))
            }
        }
        return hold(content(first))
    }

    public func stopFollowingDockChief() {
        dockChiefTask?.cancel()
        dockChiefTask = nil
    }
}
