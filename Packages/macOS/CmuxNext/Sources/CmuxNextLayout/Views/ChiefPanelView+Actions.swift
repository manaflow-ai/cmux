public import AppKit

extension ChiefPanelView {
    /// What the bar's buttons and the hand moves ask of the window.
    public struct Actions {
        /// Dock (floating) or Float (docked).
        public var toggleDock: @MainActor () -> Void
        /// Hide.
        public var hide: @MainActor () -> Void
        /// A drag or a resize ended: the floating place to keep.
        public var moved: @MainActor (ChiefPanelFrame) -> Void
        /// Stop the Chief's answer (Esc while it answers).
        public var stop: @MainActor () -> Void

        /// - Parameters:
        ///   - toggleDock: Dock or Float.
        ///   - hide: Hide.
        ///   - moved: A drag or resize ended at this floating place.
        ///   - stop: Stop the Chief's answer; nothing by default.
        public init(toggleDock: @escaping @MainActor () -> Void, hide: @escaping @MainActor () -> Void,
                    moved: @escaping @MainActor (ChiefPanelFrame) -> Void, stop: @escaping @MainActor () -> Void = {}) {
            self.toggleDock = toggleDock
            self.hide = hide
            self.moved = moved
            self.stop = stop
        }
    }
}
