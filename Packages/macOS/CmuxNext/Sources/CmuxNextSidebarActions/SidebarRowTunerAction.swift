public import CmuxNextActions

/// Command Palette "Debug: Sidebar Row Tuner" (`debug.sidebarRowTuner`, DEV and NIGHTLY; Lawrence 2026-11-12: "we need
/// to build a ui to fix the ui so i can hand tune the values"): opens the sidebar row tuning panel, one panel per
/// registry, raised when it is already open. Debug Settings > Sidebar Rows lists the same values.
@MainActor
public struct SidebarRowTunerAction {
    /// The catalog action.
    public static let id: ActionID = "debug.sidebarRowTuner"

    private let show: @MainActor () -> Void

    public init(show: @escaping @MainActor () -> Void = {}) {
        self.show = show
    }

    /// Binds the action.
    public func bind(into registry: ActionRegistry) {
        let show = show
        registry.bindEffect(Self.id, effect: { _ in
            show()
            return .done
        })
    }
}
